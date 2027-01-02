# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # Serialize-side mirror of the plan fast path: builds the output
      # tree directly through leptris's fused create_child chain — no
      # XmlElement tree, no DeclarationPlanner pass, no builder context
      # stack, no moxml wrapper minting. Serialized shapes must be the
      # plain ones (attributes, scalars, collections, nested models,
      # raw fragments, content runs); custom-method, polymorphic,
      # union, and multi-spelling rows keep the interpretive serializer
      # (their output flows through hash-shaped custom APIs).
      #
      # Ordered/mixed models serialize from element_order when the
      # instance carries one (parsed models): text runs, comments, and
      # element entries in document order, mirroring the interpretive
      # order applier — including its content-attr-first text reads
      # (mutations to the model show up) and CDATA flattening. Models
      # without element_order fall back interpretively (return nil).
      # Writer-added values the order snapshot does not cover ride the
      # OrderReconciler: the walk consumes the reconciled order and
      # unplaceable rules emit appended (the interpretive
      # apply_remaining_rules contract).
      module PlanSerializer
        SERIALIZABLE_KINDS = %i[scalar collection_native collection_cb
                                nested ordered_deferred raw content
                                content_deferred child_deferred].freeze
        PLAN_SERIALIZABLE_KINDS = SERIALIZABLE_KINDS
        CONTENT_KINDS = %i[content content_deferred].freeze
        # Rows whose nil/empty value may still render one element, per
        # the rule's value_map :to (render_nil / render_empty).
        PLACEHOLDER_KINDS = %i[scalar collection_native collection_cb
                               nested ordered_deferred child_deferred].freeze
        XML_NAMESPACE_URI = "http://www.w3.org/XML/1998/namespace"

        # Default-namespace scope of one element's children — the
        # interpretive planner's blank-namespace rule (W3C XML
        # Namespaces 1.0 §6.2): in a document whose root declares a
        # default namespace, a child in no namespace (:blank row) opts out
        # with xmlns="" — on the first such child of each parent under
        # pretty output (the interpretive writer's sibling rule), on
        # every one otherwise. The rule keys on the root's declaration,
        # not on the in-scope state: the interpretive writer opts a blank
        # child out again inside an already opted-out subtree. What the
        # opt-out does change is scope: a child spelled in
        # default-namespace form inside it re-declares its namespace.
        #
        # `default` and `prefixes` are the bindings in scope for the
        # element's own children (the root's declarations, then whatever
        # a nested element declared on itself): a nested element in a
        # namespace nothing in scope binds declares it where it appears
        # (the interpretive writer's placement for a child whose
        # namespace differs from its parent's), never on the root — only
        # one default namespace can be declared per element (W3C).
        class BlankScope
          attr_reader :root_default, :blank, :pretty, :default, :prefixes,
                      :element_form
          attr_accessor :done

          def initialize(root_default, blank, pretty, default: nil,
                         prefixes: {}, element_form: nil)
            @root_default = root_default
            @blank = blank
            @pretty = pretty
            @default = default
            @prefixes = prefixes
            @element_form = element_form
            @done = false
          end
        end

        # Reconciler host: the interpretive support modules are written
        # against the Transformation's combined surface (the reconciler
        # consumes applier helpers such as find_rule_for_element and
        # rule_discriminator), so the plan lane drives them through a
        # dedicated host holding both. The helpers are pure functions
        # of their arguments — the frozen host carries no state.
        class ReconcilerHost
          include(TransformationSupport::OrderedApplier)
          include(TransformationSupport::OrderReconciler)
          include(TransformationSupport::SkipLogic)
        end
        RECONCILER = ReconcilerHost.new.freeze
        # [attribute name, serialized name] -> CompiledRule per frozen rule
        # array (the coverage pre-check's row -> rule lookup).
        COMPILED_RULE_INDEX = {}.compare_by_identity
        # Type -> whether it hooks the XML format through its own methods.
        CUSTOM_XML_TYPE = {}.compare_by_identity
        # Fiber-local raw-fragment parse context and its nesting depth
        # (see call): one Moxml context per top-level serialization
        # instead of one per raw fragment.
        RAW_CONTEXT_KEY = :lutaml_plan_serializer_raw_context
        RAW_CONTEXT_DEPTH_KEY = :lutaml_plan_serializer_raw_context_depth
        DOC_POOL_KEY = :lutaml_plan_serializer_doc_pool
        MAX_POOLED_DOCUMENT_BYTES = 131_072
        EMPTY_ATTRIBUTES = [].freeze

        class << self
          # plan: the compiler's entry for instance's class. pretty:
          # the to_xml option — it selects the first-child-only form of
          # the blank-namespace rule, as the interpretive writer's does.
          # options: the to_xml options hash; DocumentOutput::Options
          # normalizes declaration/encoding/indent/escape_entities and
          # the other supported serialization options.
          def call(instance, plan, register = nil, pretty: false, options: nil)
            depth = (Lutaml::Context.current.read(RAW_CONTEXT_DEPTH_KEY) || 0) + 1
            Lutaml::Context.current.write(RAW_CONTEXT_DEPTH_KEY, depth)
            begin
              call_impl(instance, plan, register, pretty: pretty,
                                                  options: options)
            ensure
              release_raw_fragment_context(depth)
            end
          end

          # Build the output tree as a live Leptris::XML::Document and
          # return it without serialising to XML text. The document is
          # owned by the caller (never returned to the per-thread pool).
          # Returns nil when the instance needs the interpretive writer.
          def call_document(instance, plan, register = nil, pretty: false,
                            options: nil)
            depth = (Lutaml::Context.current.read(RAW_CONTEXT_DEPTH_KEY) || 0) + 1
            Lutaml::Context.current.write(RAW_CONTEXT_DEPTH_KEY, depth)
            begin
              call_impl(instance, plan, register, pretty: pretty,
                                                  options: options,
                                                  document: true)
            ensure
              release_raw_fragment_context(depth)
            end
          end

          def call_impl(instance, plan, register, pretty:, options:,
                        document: false)
            # A root carrying unmodeled residue needs the interpretive
            # complement merge (the delegated `model` instances carry the
            # accessor without the Complementable mixin, hence the
            # respond_to? test).
            return nil if complement_merge_required?(instance)

            model_class = model_class_for(plan, instance)
            # The child model's declared lutaml_default_register takes
            # precedence over the ambient register — the resolve_for_child
            # contract (#876); without it, child plans and attribute
            # serialization resolve in the parent context. A delegated
            # `model` instance carries the declaring class's register.
            register = Lutaml::Model::Register.resolve_for_child(
              model_class,
              register || Lutaml::Model::Config.default_register,
            )
            # A delegated `model` instance (a plain data class bound
            # through the class-level mapper, e.g. relaton's ItemData)
            # has no element_order or mutation state and the namespace
            # collector's instance walk is Serializable-bound: ordered
            # and namespaced plans keep the interpretive writer for it.
            serializable_instance = instance.is_a?(::Lutaml::Model::Serialize)
            # An ordered plan without element_order (a programmatically
            # built instance) serializes in mapping order: build_ordered
            # delegates to the row walk, matching the interpretive
            # writer's apply_standard_rules fallback.
            return nil if plan[:ordered] && !serializable_instance
            return nil if !serializable_instance &&
              NativeEmission.namespaced_tree?(plan[:tree])

            output = DocumentOutput::Options.new(options, pretty: pretty)
            pretty = output.pretty?
            escape_entities = output.escape_entities?
            root_ns_class = plan[:mapping]&.namespace_class

            # The native lane first: purely namespace-less trees emit
            # through the engine's result builder and writers, all-C
            # after the ops list — 2.4x the DOM-mint loop on the
            # audit corpus. Everything else keeps the DOM lane below
            # (namespaced spellings are instance-dependent; ordered,
            # wildcard, raw, and callback shapes are not
            # ops-expressible).
            # element_order is the order contract: a model carrying a
            # tracked one (#977) serializes through the ordered walk
            # below, not the flat schema-order native ops layout — the
            # native gate refuses those instances. A delegated instance
            # has no Serializable state for that gate to read, so it
            # takes the DOM lane (byte-identical by construction).
            return NativeEmission.emit(instance, plan, register, output) if
              !document && serializable_instance &&
                NativeEmission.compatible?(plan, instance, register)

            doc = acquire_document
            ns_ctx = Namespaces.new(instance, plan, register, model_class)
            return nil if ns_ctx.unspellable?

            root = doc.create_element(
              ns_ctx.spell(plan[:tree][:name], plan[:tree][:ns]),
            )
            doc.root = root
            ns_ctx.declare_on(root)
            # The interpretive writer's raw schemaLocation re-emission
            # (handle_schema_location): the parse-captured string rides
            # back as xsi:schemaLocation with its declaration.
            if instance.respond_to?(:raw_schema_location) &&
                instance.raw_schema_location &&
                !instance.raw_schema_location.empty?
              ns_ctx.declare_xsi_on(root)
              set_attribute(root, "xsi:schemaLocation",
                                 instance.raw_schema_location)
            end
            built = if ordered_walk?(plan, instance)
                      build_ordered(root, instance, plan, doc, register, ns_ctx,
                                    scope: ns_ctx.root_scope(pretty),
                                    escape_entities: escape_entities,
                                    element_ns_class: root_ns_class)
                    else
                      build(root, instance, plan, doc, register, ns_ctx,
                            scope: ns_ctx.root_scope(pretty),
                            escape_entities: escape_entities,
                            element_ns_class: root_ns_class)
                    end
            return nil unless built
            return doc if document

            root_xml = doc.to_xml(indent: output.indent, no_decl: true)
            result = output.finalize(root_xml, doc)
            release_document(doc, result)
            result
          end

          # One Leptris document per thread/fiber is reused across
          # small serializations (a repeated-formula workload builds the
          # same root shape thousands of times); the document's arena is
          # the per-call construction cost. The pool keeps at most two
          # documents and only accepts results under
          # MAX_POOLED_DOCUMENT_BYTES so a large document's arena is not
          # retained.
          def acquire_document
            pool = Lutaml::Context.current.fetch(DOC_POOL_KEY) { [] }
            doc = pool.pop
            return ::Leptris::XML::Document.create unless doc

            doc.clear_declaration
            doc
          end

          def release_document(doc, result)
            return unless result.is_a?(::String) &&
              result.bytesize <= MAX_POOLED_DOCUMENT_BYTES

            pool = Lutaml::Context.current.fetch(DOC_POOL_KEY) { [] }
            pool << doc if pool.length < 2
          end

          def release_raw_fragment_context(depth)
            if depth > 1
              Lutaml::Context.current.write(RAW_CONTEXT_DEPTH_KEY, depth - 1)
            else
              Lutaml::Context.current.delete(RAW_CONTEXT_DEPTH_KEY)
              Lutaml::Context.current.delete(RAW_CONTEXT_KEY)
            end
          end

          def raw_fragment_context
            Lutaml::Context.current.fetch(RAW_CONTEXT_KEY) do
              ::Moxml::Context.new(:leptris)
            end
          end

          # Namespace spelling for namespaced plans (#847): every ns
          # form resolves to a wire spelling (prefix:local, or local
          # under a default xmlns), and every distinct (prefix, uri)
          # pair is declared exactly once on the output root in
          # first-encounter order — the #1558 contract on the DOM
          # path. A nested plan's own tree ns overrides the inherited
          # one; rows without an ns form inherit.
          # Namespace spelling sourced from the interpretive writer's
          # own machinery: NamespaceCollector + DeclarationPlanner
          # decide prefix-vs-default per namespace exactly as the
          # interpretive path does — no heuristic divergence (the
          # uniword FontScheme/Image regressions). Option-bearing
          # calls (prefix: true) never reach here; the serializer's
          # plain spelling is the interpretive writer's plain
          # spelling.
          class Namespaces
            attr_reader :unspellable

            def initialize(instance, plan, register, model_class = nil)
              model_class ||= instance.class
              @register = register
              @model_prefix = nil
              @forms = {}
              @hoisted = {}
              @extra_declarations = []
              @declared = {}
              @walked = {}.compare_by_identity
              @collected_plans = {}.compare_by_identity
              @unspellable = false
              mapping = plan[:mapping]
              # The interpretive writer plans from the BUILT element
              # tree: absent attributes (nil values) and absent
              # children contribute no namespace needs, so an element
              # whose own namespace would otherwise be prefix-hoisted
              # (W3C: prefixed attributes need a prefix declaration)
              # falls back to default-ns format. Collecting from the
              # instance reproduces that — collecting from nil (type
              # analysis) hoists every declared need and diverges
              # (`<w:b xmlns:w>` vs the interpretive `<b xmlns>` when
              # val=true omits the only prefixed attribute).
              ns_prefix = if instance.respond_to?(:xml_namespace_prefix)
                            instance.xml_namespace_prefix
                          end
              collect_options = { mapper_class: model_class }
              if ns_prefix && !ns_prefix.empty?
                collect_options[:__xml_namespace_prefix] = ns_prefix
              end
              needs = Lutaml::Xml::NamespaceCollector.new(register).collect(
                instance, mapping, **collect_options
              )
              planner = Lutaml::Xml::DeclarationPlanner.new(register)
              declared_plan = planner.plan(
                model_class, mapping, needs, options: {}
              )
              declared_plan.root_node&.hoisted_declarations&.each do |prefix, uri|
                @hoisted[uri] = prefix
                @forms[uri] = { prefix: prefix, uri: uri }
              end
              # The type-analysis plan keys its hoisted set by PREFIX, and
              # its "remaining namespaces" pass hoists a nested model's
              # prefix-less namespace in default form — displacing the
              # root's own default declaration on the one nil key (the
              # MathML island under a default-namespace UnitsML root,
              # #1342). Only one default namespace can be declared per
              # element (W3C): the root keeps its own, and the nested
              # element declares its namespace where it appears
              # (qualify!). The displaced form stays spellable; it is no
              # longer a root declaration. The root's own entry is
              # restored in the form it was displaced from — default.
              model_uri = plan[:tree][:ns] && plan[:tree][:ns][:exact]
              @hoisted.delete_if do |uri, prefix|
                prefix.nil? && uri != model_uri
              end
              if model_uri && !@hoisted.key?(model_uri)
                @hoisted[model_uri] = nil
                @forms[model_uri] = { prefix: nil, uri: model_uri }
              end
              # The writer's own root decision (its rule engine's
              # DefaultPreferenceRule over the built tree): an explicitly
              # :unqualified elementFormDefault never selects the prefix
              # format by itself — only prefixed attribute needs do (W3C).
              # The planner's type-analysis path prefers the prefix format
              # here so children can omit xmlns; the writer does not.
              ns_class = mapping.namespace_class
              if ns_class&.element_form_default_set? &&
                  ns_class.element_form_default == :unqualified &&
                  ns_class.attribute_form_default != :qualified &&
                  @hoisted.key?(model_uri) && @hoisted[model_uri] &&
                  needs.type_attribute_namespaces
                      .none? { |ns| ns.uri == model_uri }
                @hoisted[model_uri] = nil
                @forms[model_uri] = { prefix: nil, uri: model_uri }
              end
              # Format preservation (the interpretive writer's
              # rule): an instance parsed from a PREFIXED source keeps
              # its prefixes — the model's own namespace hoists with
              # the instance's recorded prefix even when the fresh
              # planner preferred the default-ns format.
              if ns_prefix && !ns_prefix.empty? && model_uri &&
                  @hoisted.key?(model_uri)
                @hoisted[model_uri] = ns_prefix
                @forms[model_uri] = { prefix: ns_prefix, uri: model_uri }
              end
              # Source declaration preservation (the interpretive writer's
              # stored-plan behavior): every namespace the parsed source
              # declared on the root is declared again. The ones the
              # planner recomputed keep the planner's spelling (format
              # preservation); the rest ride along verbatim — an extra
              # vocabulary the root declared, or the prefix a captured
              # raw fragment spells. A default-namespace source that also
              # bound a declared URI to a prefix keeps that second
              # declaration (the doubly-defined root); a prefixed source
              # does not (the interpretive merge skips it).
              stored = if instance.is_a?(::Lutaml::Model::Serialize) ||
                  instance.respond_to?(:import_declaration_plan)
                         instance.import_declaration_plan
                       end
              if stored.is_a?(Lutaml::Xml::DeclarationPlan) &&
                  stored.root_node.is_a?(
                    Lutaml::Xml::DeclarationPlan::ElementNode,
                  )
                prefixed_source = ns_prefix && !ns_prefix.empty?
                stored.root_node.hoisted_declarations.each do |prefix, uri|
                  if @hoisted.key?(uri)
                    next if prefixed_source || prefix.nil? || @hoisted[uri] == prefix

                    @extra_declarations << [prefix, uri]
                  else
                    @hoisted[uri] = prefix
                    @forms[uri] = { prefix: prefix, uri: uri }
                  end
                end
              end
              collect_used(instance, plan, plan[:tree])
              # #1124: under the attribute-qualified wire-form doctrine,
              # a CONSTRUCTED instance (no parse provenance - no
              # element_order AND no stored input declaration plan)
              # whose namespace qualifies its attributes spells the
              # whole document prefixed; rows compiled without an ns
              # form (own-namespace children under element_form_default
              # :qualified) take the model prefix instead of falling
              # into no namespace.
              ns_class = mapping.namespace_class
              element_order = if instance.respond_to?(:element_order)
                                instance.element_order
                              end
              # A parsed model carries a complement (the parse-provenance
              # record) and/or the stored declaration plan; a constructed
              # model may still carry element_order when order tracking is
              # enabled on its builder, so element_order alone does not
              # mark source provenance.
              parsed_complement = instance.respond_to?(:complement) &&
                instance.complement
              constructed = !stored.is_a?(
                Lutaml::Xml::DeclarationPlan,
              ) && (element_order.nil? || !parsed_complement)
              if constructed && ns_class &&
                  ns_class.attribute_form_default == :qualified &&
                  !ns_class.prefix_default.to_s.empty?
                @model_prefix = ns_class.prefix_default.to_s
              end
              @parsed = !constructed
              @default_namespace = @hoisted.any? { |_uri, prefix| prefix.nil? }
              # The interpretive DeclarationPlanner's effective
              # default_ns_element_form_default for the root's children: an
              # explicit form on the root's namespace applies only when the
              # root declares that namespace as the default; otherwise the
              # children see no explicit form.
              ns_class = mapping.namespace_class
              @root_element_form =
                if @default_namespace && ns_class&.element_form_default_set?
                  ns_class.element_form_default
                end
            end

            def unspellable?
              @unspellable
            end

            # Per-call cache for the attribute prefix map of one plan:
            # lives on this Namespaces context (one per serialization), not
            # on the cached plan — a plan-level identity cache keyed by the
            # context retained one entry per to_xml call.
            def attr_prefixes_for(plan)
              cache = (@attr_prefixes_cache ||= {}.compare_by_identity)
              return cache[plan] if cache.key?(plan)

              cache[plan] = yield
            end

            # The xsi prefix for a raw xsi:schemaLocation — declared once
            # with the plan's other declarations (a parsed source's own
            # declaration is kept above).
            def declare_xsi_on(root)
              uri = Lutaml::Xml::W3c::XsiNamespace.uri
              return if @declared[uri]

              root.add_namespace_definition(
                Lutaml::Xml::W3c::XsiNamespace.prefix_default, uri
              )
              @declared[uri] = true
            end

            # Whether the root declares a default namespace — every
            # element then has one in scope until a :blank child opts
            # out with xmlns="".
            attr_reader :default_namespace

            # The scope the root's children are built under: the root's
            # own declarations are the bindings in scope.
            def root_scope(pretty)
              BlankScope.new(default_namespace, false, pretty,
                             default: default_namespace_uri,
                             prefixes: hoisted_prefixes,
                             element_form: @root_element_form)
            end

            # Called again for every element serialized. @forms is final
            # once built, so a tree already walked can add nothing.
            def collect(tree)
              return if @walked.key?(tree)

              @walked[tree] = true
              check(tree[:ns])
              (tree[:attributes] || []).each { |a| check(a[:ns]) }
              (tree[:children] || []).each do |row|
                check(row[:ns]) if row[:ns].is_a?(Hash)
                collect(row[:plan]) if row[:kind] == :nested && row[:plan]
              end
            end

            # Whether every exact namespace form the plan's tree can
            # spell is declared. The plan caches its forms once across
            # serializations; checking them against this call's declared
            # forms replaces the per-element plan-tree walk.
            def collect_plan(plan)
              return if @unspellable || @collected_plans.key?(plan)

              @collected_plans[plan] = true
              PlanSerializer.collect_tree_forms(plan).each do |form|
                check(form)
                return if @unspellable
              end
            end

            # Namespace forms the instance can actually reach. A nested
            # child plan is walked only for values present on the
            # instance: the static plan tree can carry namespace islands
            # no instance value uses (the unitsml extension under a
            # metanorma-extension without unitsml content), which the
            # planner therefore did not declare and no emitted element
            # needs. Those islands are declared on their own element when
            # a value is present (declare_on_self).
            def collect_used(instance, plan, tree)
              return if @walked.key?(tree)

              @walked[tree] = true
              check(tree[:ns])
              (tree[:attributes] || []).each_with_index do |a, index|
                next unless a[:ns].is_a?(Hash)
                next unless attribute_used?(instance, plan, index)

                check(a[:ns])
              end
              rows = plan ? plan[:rows] : []
              (tree[:children] || []).each_with_index do |row, index|
                check(row[:ns]) if row[:ns].is_a?(Hash)
                next unless row[:kind] == :nested && row[:plan]

                entry = rows[index]
                next unless entry

                _rule, attr, _kind, _spelling, delegate = entry
                next unless attr

                value = if delegate
                          target = instance.public_send(delegate)
                          target&.public_send(attr.name)
                        else
                          instance.public_send(attr.name)
                        end
                ::Lutaml::Xml::Leptris::ValueItems.each_item(value) do |item|
                  next unless item

                  child_plan = plan_for_tree(row[:plan])
                  if child_plan
                    collect_used(item, child_plan, row[:plan])
                  else
                    collect(row[:plan])
                  end
                end
              end
            end

            def plan_for_tree(tree)
              mapping = tree[:mapping]
              klass = mapping&.mapper_class
              return nil unless klass

              PlanCompiler.compile(klass, tree[:mapping_register])
            end

            # Whether an attribute row's value reaches the output: the same
            # RenderPolicy decision write_attribute applies. Absent rows
            # contribute no namespace needs; the static plan tree carries
            # optional attribute rows whose namespaces the instance never
            # uses (a patched UnitsML attribute on an Mml::V3::Mrow, for
            # example), and those forms must not mark the plan unspellable.
            def attribute_used?(instance, plan, index)
              attr_rows = plan && plan[:attr_rows]
              entry = attr_rows && attr_rows[index]
              return true unless entry

              rule, attr, _name, delegate = entry
              return true unless attr

              target = delegate ? instance.public_send(delegate) : instance
              return false if target.nil?

              value = target.public_send(attr.name)
              to_map = rule.value_map(:to)
              if ::Lutaml::Model::Utils.uninitialized?(value)
                !(to_map[:omitted].nil? || to_map[:omitted] == :omitted)
              elsif value.nil?
                to_map[:nil] != :omitted
              elsif ::Lutaml::Model::Utils.empty?(value)
                to_map[:empty] != :omitted
              else
                rule.render?(value, target)
              end
            end

            # An exact form the planner did not declare cannot be
            # spelled — the serializer falls back interpretively.
            def check(ns_form)
              return if ns_form.nil? || ns_form == :none || ns_form == :any

              uri = ns_form[:exact]
              @unspellable = true if uri && !@forms.key?(uri)
            end

            # The planner's hoisted prefix for a URI (nil when hoisted
            # as the default namespace).
            def prefix_for(uri)
              @hoisted[uri]
            end

            # The prefix an exact form spells with: the one the root
            # declares the URI under, else the form's own (a nested
            # element's declared prefix, declared on that element).
            def spelled_prefix(form)
              return prefix_for(form) unless form.is_a?(::Hash)

              uri = form[:exact]
              prefix = if form[:nested]
                         # A nested element's decided form: its recorded
                         # prefix outranks a root declaration of the same
                         # URI (the doubly-defined `<a:leaf>` under
                         # `xmlns=A xmlns:a=A`).
                         form[:prefix]
                       elsif @hoisted.key?(uri)
                         @hoisted[uri]
                       else
                         form[:prefix]
                       end
              prefix.to_s.empty? ? nil : prefix
            end

            # The form a nested element spells through: its plan's tree
            # form carrying the prefix the nested model's own root
            # decision gives its namespace — the instance's recorded
            # prefix (format preservation), else the planner's decision
            # for the nested class, which is the interpretive writer's
            # form for the nested element (a prefix-default island built
            # in memory spells `<leaf xmlns=P>`, not `<p:leaf>`). A URI
            # the root declares spells with the root's form.
            #
            # Returns nil — unspellable, the document takes the
            # interpretive lane — for a PARSED document whose nested
            # class declares a prefix the decision does not use: its
            # source may have spelled the island with that prefix
            # (`<p:leaf xmlns:p=P>`), and the walk capture carries no
            # element prefix to tell; the interpretive writer reads the
            # prefix off the instance and preserves it.
            def nested_form(item, child_plan)
              form = child_plan[:tree][:ns]
              return form unless form.is_a?(::Hash)
              return form if @hoisted.key?(form[:exact])

              recorded = item.xml_namespace_prefix if
                item.respond_to?(:xml_namespace_prefix)
              prefix = if recorded && !recorded.empty?
                         recorded
                       else
                         cache = (@nested_prefixes ||= {}.compare_by_identity)
                         if cache.key?(child_plan)
                           cache[child_plan]
                         else
                           cache[child_plan] = root_prefix_for(
                             child_plan[:model_class] || item.class,
                             child_plan,
                           )
                         end
                       end
              return form if prefix.to_s == form[:prefix].to_s
              return nil if @parsed && !form[:prefix].to_s.empty?

              { exact: form[:exact], prefix: prefix, nested: true }
            end

            # The planner's hoisted prefix for a class's own namespace
            # when the class is a document root (nil for the
            # default-namespace form) — its type-analysis decision.
            def root_prefix_for(klass, child_plan)
              mapping = child_plan[:mapping]
              uri = child_plan[:tree][:ns][:exact]
              root_prefix_for_mapping(klass, mapping, uri)
            end

            def root_prefix_for_mapping(klass, mapping, uri)
              needs = Lutaml::Xml::NamespaceCollector.new(@register).collect(
                nil, mapping, mapper_class: klass
              )
              declared = Lutaml::Xml::DeclarationPlanner.new(@register).plan(
                klass, mapping, needs, options: {}
              )
              declared.root_node&.hoisted_declarations&.key(uri)
            end

            # The namespace form of a deferred child element (one whose
            # model has no compiled plan): the same hoisted-first /
            # recorded-prefix / class-root-decision contract as
            # #nested_form, with the element's own form option
            # overriding the format per ElementFormOptionRule. Returns
            # nil when a parsed source's prefix cannot be spelled (the
            # caller falls back to the interpretive writer).
            def deferred_form(item, klass, xml_element)
              mapping = klass&.mappings_for(:xml, @register)
              ns_class = mapping&.namespace_class || xml_element&.namespace_class
              return nil unless ns_class

              uri = ns_class.uri.to_s
              form = { exact: uri, prefix: ns_class.prefix_default&.to_s }
              return form if @hoisted.key?(uri)

              form_option = xml_element&.form
              if form_option == :unqualified
                return { exact: uri, prefix: nil, nested: true }
              elsif form_option == :qualified
                prefix = xml_element.xml_namespace_prefix
                prefix = ns_class.prefix_default if prefix.to_s.empty?
                prefix = nil if prefix.to_s.empty?
                return { exact: uri, prefix: prefix, nested: true }
              end

              recorded = item.xml_namespace_prefix if
                item.respond_to?(:xml_namespace_prefix)
              if recorded && !recorded.empty?
                return form if recorded == form[:prefix].to_s
                return nil if @parsed && !form[:prefix].to_s.empty?

                return { exact: uri, prefix: recorded, nested: true }
              end

              prefix = if klass
                         cache = (@deferred_prefixes ||= {}.compare_by_identity)
                         if cache.key?(klass)
                           cache[klass]
                         else
                           cache[klass] =
                             root_prefix_for_mapping(klass, mapping, uri)
                         end
                       elsif ns_class.attribute_form_default == :qualified
                         ns_class.prefix_default&.to_s
                       end
              prefix = nil if prefix.to_s.empty?
              return form if prefix.to_s == form[:prefix].to_s
              return nil if @parsed && !form[:prefix].to_s.empty?

              { exact: uri, prefix: prefix, nested: true }
            end

            # The wire spelling for a local name under this form: the
            # declared prefix for the URI, or unprefixed when the URI is
            # in default-namespace form.
            def spell(local, ns_form = nil)
              # A mapped name that spells a prefix ("m:properties") is the
              # wire spelling itself, and the declaration binds that prefix
              # (lutaml#1980); prepending another one would double it.
              return local if local.to_s.include?(":")

              if ns_form.nil?
                # No row ns: the element belongs to the model's own
                # namespace (element_form_default :qualified) - under
                # the attribute-qualified doctrine it spells with the
                # model's declared prefix (#1124).
                return @model_prefix ? "#{@model_prefix}:#{local}" : local
              end

              prefix = if ns_form.is_a?(Hash)
                         spelled_prefix(ns_form)
                       else
                         uri = @forms.key?(ns_form) ? @forms[ns_form][:uri] : nil
                         uri ? @hoisted[uri] : nil
                       end
              prefix ? "#{prefix}:#{local}" : local
            end

            def form_for(ns_form)
              return nil if ns_form.nil? || ns_form == :none

              ns_form.is_a?(Hash) ? { prefix: spelled_prefix(ns_form), uri: ns_form[:exact] } : @forms[ns_form]
            end

            # The ns form a row is spelled through. A row whose wire name
            # spells a prefix ("m:entry") spells its namespace under that
            # prefix — the doubly-defined shape, so qualify! declares
            # xmlns:m on the row element when no in-scope declaration
            # binds it — whichever prefix the root hoisted the URI under
            # (lutaml#1994). A form without a URI (blank/unqualified, or
            # a symbol) is returned unchanged.
            def row_form(name, form)
              prefix = name_prefix(name)
              return form unless prefix && form.is_a?(::Hash) &&
                form[:exact]

              return form if spelled_prefix(form).to_s == prefix

              { exact: form[:exact], prefix: prefix, nested: true }
            end

            # The prefix a wire name spells ("m:entry" => "m"); URI-form
            # names carry a namespace, not a prefix.
            def name_prefix(name)
              name = name.to_s
              return nil if name.include?("://") || name.start_with?("urn:")

              index = name.index(":")
              index&.positive? ? name[0...index] : nil
            end

            # Declaration order matches the interpretive writer: the
            # prefixed namespaces sorted by prefix, the default
            # namespace last.
            def declare_on(root, _attr_form_prefix = nil)
              @hoisted.sort_by { |_uri, prefix| [prefix ? 0 : 1, prefix.to_s] }
                .each do |uri, prefix|
                  # The xml prefix is implicitly bound (Namespaces 1.0
                  # §3) — the interpretive writer never declares it.
                  next if uri.nil? || uri == XML_NAMESPACE_URI ||
                    @declared[uri]

                  @declared[uri] = true
                  root.add_namespace_definition(prefix, uri)
                end
              @extra_declarations.each do |prefix, uri|
                next if uri.nil? || uri == XML_NAMESPACE_URI ||
                  @declared[[prefix, uri]]

                @declared[[prefix, uri]] = true
                root.add_namespace_definition(prefix, uri)
              end
            end

            private

            # The URI the root declares as the default namespace, if any.
            def default_namespace_uri
              entry = @hoisted.find { |_uri, prefix| prefix.nil? }
              entry&.first
            end

            # The prefix bindings the root declares.
            def hoisted_prefixes
              prefixes = {}
              @hoisted.each do |uri, prefix|
                prefixes[prefix] = uri unless prefix.nil?
              end
              @extra_declarations.each do |prefix, uri|
                prefixes[prefix] = uri unless prefix.nil?
              end
              prefixes
            end
          end

          # Whether the compiled plan is serialize-shaped. Ordered/mixed
          # models serialize through build_ordered from element_order;
          # plain models through plan rows.
          def serializable?(plan)
            # A type-only (rootless) plan is a nested child plan only:
            # the standalone writer has no root element to spell and
            # raises NoRootMappingError interpretively.
            return false if plan[:rootless]

            serializable_rows?(plan)
          end

          # Whether every row has a serializer-supported shape. Nested
          # child plans are held to the same contract: a polymorphic or
          # custom-method row inside a child cannot ride the plan walk
          # (the builder would silently skip it), so the parent document
          # must fall back interpretively.
          def serializable_rows?(plan)
            plan[:rows].all? do |_rule, _attr, kind, _sp, _del|
              PLAN_SERIALIZABLE_KINDS.include?(kind)
            end
          end

          # Rows that repeat an earlier element rule's target attribute:
          # spelling-tolerance aliases (lutaml#765) and inherited rules
          # redeclared by a subclass both stay in the plan for hydration,
          # while the interpretive writer serializes the value once under
          # the first declared rule (Transformation#duplicate_element_rules).
          # The write walks skip these repeats.
          def duplicate_row_indexes(plan)
            plan[:duplicate_row_indexes] ||= begin
              seen = {}
              duplicates = {}
              plan[:rows].each_with_index do |entry, index|
                rule, attr, kind = entry
                next if attr.nil? || CONTENT_KINDS.include?(kind)
                next if rule.raw_mapping?

                key = attr.name.to_s
                if seen.key?(key)
                  duplicates[index] = true
                else
                  seen[key] = true
                end
              end
              duplicates
            end
          end

          private

          def register
            Lutaml::Model::Config.default_register
          end

          def build(element, instance, plan, doc, reg = nil, ns_ctx = nil,
                    inherited_ns = nil, scope: nil, escape_entities: false,
                    element_ns_class: nil)
            reg ||= register
            write_attributes(element, instance, plan, reg, ns_ctx)
            ns_index = ns_index_for(plan)
            nested_plans = nested_plans_for(plan)
            shared_collections = plan[:shared_collections]
            # Declared outside the row loop: a variable first assigned
            # inside the block would be block-local, reset per iteration.
            emitted = nil
            duplicates = duplicate_row_indexes(plan)
            # rubocop:disable-next Metrics/BlockLength -- row-kind dispatch table
            plan[:rows].each_with_index do |(rule, attr, kind, spelling, delegate, row_type), row_index|
              next if duplicates[row_index]

              value = value_of(instance, attr, delegate)
              next unless render_value?(rule, value, instance, delegate)

              case kind
              when :scalar
                # Multi-capture parity: an attribute that collected
                # several occurrences serializes one element per item,
                # as the interpretive writer does. A plain scalar skips
                # the Array() wrap — the common case.
                name = row_name(rule, spelling)
                form = spelled_form(ns_index[name] || inherited_ns,
                                    inherited_ns, plan)
                form = ns_ctx.row_form(name, form) if ns_ctx
                blank = row_blank?(rule, ns_index[name] || inherited_ns, scope)
                spelled = spell(ns_ctx, name, form)
                placeholder = placeholder_for(rule, value)
                if placeholder
                  qualify!(add_leaf(element, spelled, nil, doc,
                                    attrs: rule.when_attribute,
                                    xsi_nil: placeholder == :xsi_nil,
                                    escape_entities: escape_entities),
                           form, blank, scope, ns_ctx)
                elsif !value.is_a?(::Array)
                  qualify!(add_leaf(element, spelled,
                                    scalar_text(value, attr, reg), doc,
                                    attrs: rule.when_attribute, cdata: rule.cdata,
                                    escape_entities: escape_entities),
                           form, blank, scope, ns_ctx)
                else
                  value.each do |item|
                    qualify!(add_leaf(element, spelled,
                                      scalar_text(item, attr, reg), doc,
                                      attrs: rule.when_attribute, cdata: rule.cdata,
                                      escape_entities: escape_entities),
                             form, blank, scope, ns_ctx)
                  end
                end
              when :collection_native, :collection_cb
                # A collection several rows feeds holds one merged value
                # (lutaml#1356): the walk's writer emits it under
                # the first of its rows and nothing under the rest.
                if shared_collections&.include?(attr.name)
                  next if (emitted ||= {})[attr.name]

                  (emitted ||= {})[attr.name] = true
                end
                name = rule.name.to_s
                form = spelled_form(ns_index[name] || inherited_ns,
                                    inherited_ns, plan)
                form = ns_ctx.row_form(name, form) if ns_ctx
                emit_collection(element, spell(ns_ctx, name, form), form,
                                row_blank?(rule, ns_index[name] || inherited_ns, scope),
                                rule, attr, value, doc, reg, scope, ns_ctx,
                                escape_entities: escape_entities)
              when :nested, :ordered_deferred
                name = row_name(rule, spelling)
                placeholder = placeholder_for(rule, value) if
                  ValueItems.item_count(value).zero?
                if placeholder
                  form = spelled_form(ns_index[name] || inherited_ns,
                                      inherited_ns, plan)
                  form = ns_ctx.row_form(name, form) if ns_ctx
                  qualify!(add_leaf(element, spell(ns_ctx, name, form),
                                    nil, doc, xsi_nil: placeholder == :xsi_nil,
                                              escape_entities: escape_entities),
                           form, row_blank?(rule, ns_index[name] || inherited_ns, scope),
                           scope, ns_ctx)
                end
                ValueItems.each_item(value) do |item|
                  next unless item

                  # A nested value carrying an unmodeled residue
                  # complement is merged by the interpretive child
                  # transformation (ComplementSupport.merge): the plan
                  # lane has no complement merge, so the document keeps
                  # the interpretive writer.
                  return nil if complement_merge_required?(item)

                  # Keyed by the member class alone: the compiled plan
                  # is a function of (class, register), and the row's
                  # own wire name is spelled separately — the old
                  # [class, name] pair minted one Array per emitted
                  # nested item (round-9 emission audit, #1359).
                  child_plan = nested_child_plan(nested_plans, item.class, reg,
                                                 row_type || attr.type(reg))
                  # A value whose own class has no compiled plan (an
                  # ad-hoc subclass, a shape that opted out — e.g. a
                  # mixed-content formatted reference) still serializes
                  # through the interpretive rule application under this
                  # element's namespace scope.
                  unless child_plan
                    return nil unless serialize_deferred_value?(
                      element, instance, rule, attr, item, doc, reg, ns_ctx,
                      scope, plan, element_ns_class, escape_entities
                    )

                    next
                  end

                  row_ns = nested_child_ns(child_plan, ns_index[name],
                                           inherited_ns, plan[:tree][:ns],
                                           rule)
                  row_ns = ns_ctx.nested_form(item, child_plan) if ns_ctx &&
                    row_ns.equal?(child_plan[:tree][:ns])
                  return nil if unspellable_child_ns?(row_ns, child_plan)

                  form = spelled_form(row_ns, inherited_ns, plan)
                  form = ns_ctx.row_form(name, form) if ns_ctx
                  # The ROW's wire name wins over the child plan's
                  # root — distinct rows (sz, szCs) share one class.
                  child = create_child(element, spell(ns_ctx, name, form))
                  child_scope = subtree_scope(
                    scope,
                    qualify!(child, form, row_blank?(rule, row_ns, scope),
                             scope, ns_ctx),
                  )
                  ns_ctx&.collect_plan(child_plan)
                  child_scope = scope_with_element_form(
                    child_scope,
                    child_scope_form(scope, child_scope, form,
                                     child_plan[:mapping]&.namespace_class,
                                     ns_ctx),
                  )
                  child_ns = child_effective_ns_class(
                    child_plan, rule, element_ns_class
                  )
                  if ordered_walk?(child_plan, item)
                    build_ordered(child, item, child_plan,
                                  doc, reg, ns_ctx, form,
                                  scope: child_scope,
                                  escape_entities: escape_entities,
                                  element_ns_class: child_ns) || return
                  else
                    build(child, item, child_plan, doc, reg, ns_ctx, form,
                          scope: child_scope,
                          escape_entities: escape_entities,
                          element_ns_class: child_ns) || return
                  end
                end
              when :raw
                ValueItems.each_item(value) do |raw|
                  append_raw_fragment(element, raw.to_s, doc)
                end
              when :child_deferred
                # A plan-less child carrying a value: the subtree is
                # built through the interpretive transformation rule
                # application in this element's namespace context (see
                # #serialize_deferred_value?). An empty deferred row
                # renders its value_map placeholder leaf (xsi:nil or
                # blank), matching the interpretive apply_rule contract,
                # or nothing when the policy omits it.
                if ValueItems.item_count(value).zero?
                  placeholder = placeholder_for(rule, value)
                  next unless placeholder

                  name = row_name(rule, spelling)
                  form = spelled_form(ns_index[name] || inherited_ns,
                                      inherited_ns, plan)
                  form = ns_ctx.row_form(name, form) if ns_ctx
                  qualify!(add_leaf(element, spell(ns_ctx, name, form),
                                    nil, doc,
                                    attrs: rule.when_attribute,
                                    xsi_nil: placeholder == :xsi_nil,
                                    escape_entities: escape_entities),
                           form, row_blank?(rule, ns_index[name] || inherited_ns, scope),
                           scope, ns_ctx)
                  next
                end

                return nil unless serialize_deferred_value?(
                  element, instance, rule, attr, value, doc, reg, ns_ctx,
                  scope, plan, element_ns_class, escape_entities
                )
              when :content, :content_deferred
                if value.is_a?(::Array)
                  # The interpretive apply_mixed_content: the runs
                  # interleave with the element children emitted so far
                  # — the first before the first element, each next one
                  # after an element, a trailing run appended.
                  interleave_runs(element, value, doc, cdata: rule.cdata,
                                                       escape_entities: escape_entities)
                else
                  append_text(element, value.to_s, doc, cdata: rule.cdata,
                                                        escape_entities: escape_entities)
                end
              end
            end
          end

          # Per-plan lazy indexes: the name→ns lookup and the
          # per-class child-plan resolution are per-instance calls on
          # the serialize hot path — memoized once per compiled plan
          # they cost nothing per row (the old per-row children#find
          # plus PlanCompiler key arrays were ~4 allocs/row).
          def ns_index_for(plan)
            plan[:ns_index] ||= begin
              h = {}
              (plan[:tree][:children] || []).each do |r|
                h[r[:name]] = r[:ns] unless h.key?(r[:name])
              end
              h
            end
          end

          # Member class -> compiled child plan. The plan is a function
          # of (class, register) alone; the row's wire name is spelled
          # separately, so the memo key is the class itself (a key
          # Array per emitted item was the round-9 audit's DOM-lane
          # finding, #1359).
          def nested_plans_for(plan)
            plan[:nested_plans] ||= {}
          end

          # The compiled child plan for a nested item, memoised per
          # plan. PlanCompiler.compile answers nil for an opted-out
          # child; the caller hands the document to the interpretive
          # writer (lutaml#1886). A delegated `model` value (a plain
          # data class, e.g. relaton's ItemData) has no mapping of its
          # own: the interpretive writer builds it through the row's
          # declared attribute type's transformation, and the plan
          # resolves that type's plan the same way.
          def nested_child_plan(nested_plans, child_class, reg,
                                declared_type = nil)
            plan = if child_class.is_a?(Class) &&
                child_class.include?(::Lutaml::Model::Serialize)
              nested_plans[child_class] ||
                (nested_plans[child_class] =
                   PlanCompiler.compile(child_class, reg))
            elsif declared_type.is_a?(Class) &&
                declared_type.include?(::Lutaml::Model::Serialize)
              nested_plans[declared_type] ||
                (nested_plans[declared_type] =
                   PlanCompiler.compile(declared_type, reg))
            end
            plan if plan && serializable_rows?(plan)
          end

          # The row's exact element URI — the child type's namespace,
          # the same source the interpretive matcher dispatches by for
          # (URI, local) element identity. Nil for scalar/raw/content
          # rows (any-qualification binding). Memoized per plan (rules
          # are stable per compiled plan).
          def row_exact_uri(rule, attr, kind, type, reg, plan)
            return nil unless %i[nested ordered_deferred].include?(kind)

            cache = plan[:row_exact_uris] ||= {}.compare_by_identity
            return cache[rule] if cache.key?(rule)

            child_type = type || attr.type(reg)
            child_plan = child_type && PlanCompiler.compile(child_type, reg)
            tree_ns = child_plan && child_plan[:tree][:ns]
            cache[rule] = tree_ns.is_a?(Hash) ? tree_ns[:exact] : tree_ns
          end

          def ordered_layout_for(plan, inherited_ns, ns_index, reg)
            # Keyed by the inherited form's value: the per-element
            # namespace form hashes are rebuilt per call, so an identity
            # cache recomputed the layout (and retained one entry) per
            # element.
            cache = plan[:ordered_layouts] ||= {}
            key = if inherited_ns.is_a?(::Hash)
                    [inherited_ns[:exact], inherited_ns[:prefix],
                     inherited_ns[:nested] == true]
                  else
                    inherited_ns
                  end
            return cache[key] if cache.key?(key)

            rows_by_name = {}
            name_keys = ::Hash.new { |h, k| h[k] = [] }
            plan[:rows].each_with_index do |(rule, attr, kind, spelling, delegate, type), row_index|
              next unless rule.name

              exact = row_exact_uri(rule, attr, kind, type, reg, plan)
              name = rule.name.to_s
              row_key = exact ? [exact, name] : [nil, name]
              skip_untouched = attr && attr.default_kind == :none &&
                !attr.derived? && rule.custom_methods.empty? &&
                delegate.nil? && rule.delegate.nil? && attr.delegate.nil? &&
                !rule.render_default
              rows_by_name[row_key] ||= [rule, attr, kind, spelling,
                                         delegate,
                                         ns_index ? ns_index[name] || inherited_ns : inherited_ns,
                                         row_index, skip_untouched]
              name_keys[name] << row_key
            end
            name_keys.default = nil
            cache[key] = [rows_by_name, name_keys]
          end

          # Per-attr-row wire name and [rule, attr, delegate] entry —
          # static per compiled plan; the attribute walks used to pair
          # them up per element (name string, entry Array and lookup
          # Hash on every element of the document — round-9 emission
          # audit, #1359).
          def attr_row_entries_for(plan)
            plan[:attr_row_entries] ||= plan[:attr_rows].map do |rule, attr, _sp, delegate|
              [rule.name.to_s, [rule, attr, delegate]]
            end
          end

          def attr_rows_by_name_for(plan)
            plan[:attr_rows_by_name] ||= attr_row_entries_for(plan)
              .each_with_object({}) do |(name, entry), h|
                h[name] = entry
              end
          end

          def attr_row_names_for(plan)
            plan[:attr_row_names] ||= attr_row_entries_for(plan).map(&:first)
          end

          # leptris#1941: the ordered-layout helpers are shared with
          # NativeEmission's element_order replay — public class-method
          # surface (everything below stays private). The attr-row memos
          # serve the ops lane's attribute ops (same reason).
          public :ns_index_for, :nested_plans_for, :ordered_layout_for,
                 :attr_row_entries_for, :attr_rows_by_name_for,
                 :attr_row_names_for

          # Element_order-driven emission (the interpretive order
          # applier's contract): text runs and comments verbatim, each
          # element entry consuming the next item of its collection
          # (document order). Text reads prefer the content attribute
          # when it lines up with the text-node count, so mutations to
          # the model are reflected; element_order text is the fallback.
          # PIs drop (interpretive parity). A nested ordered instance
          # without element_order (built by Ruby, not parsed) falls
          # back to declaration order — the interpretive behavior.
          def build_ordered(element, instance, plan, doc, reg = nil,
                            ns_ctx = nil, inherited_ns = nil, scope: nil,
                            escape_entities: false, element_ns_class: nil)
            # A delegated `model` instance carries no element_order or
            # mutation state: ordered plans keep the interpretive writer
            # for it (the caller falls back when this answers nil).
            return nil unless instance.is_a?(::Lutaml::Model::Serialize)

            # An empty element_order (a parsed childless element) is the
            # interpretive writer's apply_standard_rules case too: the
            # row walk keeps content runs an empty order would drop
            # (a parsed self-closing mixed element carries content [""]
            # and spells as the open/close pair).
            if instance.element_order.nil? || instance.element_order.empty?
              return build(element, instance, plan, doc, reg, ns_ctx,
                           inherited_ns, scope: scope,
                                         escape_entities: escape_entities,
                                         element_ns_class: element_ns_class)
            end
            return nil if shared_name_partition?(plan)

            reg ||= register
            duplicates = duplicate_row_indexes(plan)
            ns_ctx&.collect_plan(plan)
            write_attributes(element, instance, plan, reg, ns_ctx)
            ns_index = ns_ctx ? ns_index_for(plan) : nil
            # (URI, local) row keys — the interpretive matcher's
            # typed-element identity: same-name rows in different
            # namespaces (w14:docId vs w15:docId) must not share one
            # dispatch slot. Name-keyed rows (no exact URI) bind any
            # qualification. The layout is static per (plan, inherited
            # ns) — the reconciliation corpus re-serializes thousands
            # of same-shaped paragraphs, so it is memoized.
            rows_by_name, name_keys =
              ordered_layout_for(plan, inherited_ns, ns_index, reg)
            content_entry = plan[:rows].find do |rule, _attr, kind, _sp, _del|
              CONTENT_KINDS.include?(kind) && rule.name.nil?
            end
            # Writer-added values sit outside the order snapshot — the
            # reconciler inserts their entries at the interpretive
            # anchors and returns the rules it could not place for
            # appended emission (silent drops are data loss). The
            # reconciler speaks CompiledRule — the interpretive
            # transformation's memoized set; the plan's MappingRule
            # rows cannot drive it. A pristine instance skips the scan
            # only when its order covers every value: the mutation
            # flag cannot see in-place collection growth (`items <<
            # x` never reaches a setter), so coverage is measured
            # against the values first.
            rules = if instance.mutated_after_parse? ||
                order_uncovered?(instance, plan, rows_by_name,
                                 name_keys, instance.element_order, reg)
                      compiled_rules_for(model_class_for(plan, instance), reg)
                    end
            if rules
              order, fallback_rules =
                RECONCILER.reconciled_element_order(instance, rules, {})
            else
              order = instance.element_order
              fallback_rules = []
            end
            element_indices = ::Hash.new(0)
            content_attr = content_entry && content_entry[1]
            content_value = content_attr &&
              value_of(instance, content_attr, content_entry[4])
            text_node_count = order.count { |o| order_entry?(o) && o.type == "Text" }
            use_content_index = content_value.is_a?(Array) &&
              content_value.length == text_node_count
            content_cdata = content_entry && content_entry[0].cdata
            text_node_index = 0

            # rubocop:disable-next Metrics/BlockLength -- order-entry dispatch table
            order.each do |object|
              # element_order is a public accessor: entries that are not
              # order entries (no #type) exist in the wild and are
              # skipped like the interpretive applier skips them.
              next unless order_entry?(object)

              case object.type
              when "Text"
                text = if content_attr && !content_value.nil?
                         if use_content_index
                           content_value[text_node_index].to_s
                         elsif !content_value.is_a?(Array) && text_node_count <= 1
                           content_value.to_s
                         else
                           object.text_content || object.name
                         end
                       else
                         object.text_content || object.name
                       end
                text_node_index += 1
                next if text.nil?
                # Mixed content keeps whitespace; ordered-only skips it
                next if content_attr.nil? && text.strip.empty?

                element.add_child(
                  text_node(doc, text, content_cdata,
                            escape_entities: escape_entities),
                )
              when "Comment"
                element.add_child(doc.create_comment(object.text_content))
              when "Element"
                dispatch_key = dispatch_key_for(object, rows_by_name, name_keys)
                entry = rows_by_name[dispatch_key]
                next unless entry

                row_rule, attr, kind, _spelling, delegate, row_ns,
                  row_index = entry
                next if duplicates[row_index]

                value = value_of(instance, attr, delegate)
                blank = row_blank?(row_rule, row_ns, scope)
                row_ns = spelled_form(row_ns, inherited_ns, plan)
                row_ns = ns_ctx.row_form(object.name, row_ns) if ns_ctx
                spelled = spell(ns_ctx, object.name, row_ns)
                case kind
                when :collection_native, :collection_cb
                  index = element_indices[dispatch_key]
                  if index < ValueItems.item_count(value)
                    element_indices[dispatch_key] += 1
                    next if ValueItems.item_at(value, index).nil? &&
                      nil_omitted?(row_rule)

                    qualify!(add_leaf(element, spelled,
                                      scalar_text(ValueItems.item_at(value, index), attr, reg), doc,
                                      attrs: row_rule.when_attribute, cdata: row_rule.cdata,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                  elsif index.zero? && (placeholder = placeholder_for(row_rule, value))
                    element_indices[dispatch_key] += 1
                    qualify!(add_leaf(element, spelled, nil, doc,
                                      attrs: row_rule.when_attribute,
                                      xsi_nil: placeholder == :xsi_nil,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                  end
                when :nested, :ordered_deferred
                  item = if attr.collection?
                           index = element_indices[dispatch_key]
                           if index < ValueItems.item_count(value)
                             element_indices[dispatch_key] += 1
                             ValueItems.item_at(value, index)
                           elsif index.zero? &&
                               (placeholder = placeholder_for(row_rule, value))
                             element_indices[dispatch_key] += 1
                             qualify!(add_leaf(element, spelled, nil, doc,
                                               xsi_nil: placeholder == :xsi_nil,
                                               escape_entities: escape_entities),
                                      row_ns, blank, scope, ns_ctx)
                             next
                           end
                         else
                           element_indices[dispatch_key] += 1 unless value.nil?
                           value
                         end
                  if item.nil?
                    # A singular nil renders its policy's leaf, or nothing.
                    placeholder = placeholder_for(row_rule, value)
                    next unless placeholder

                    qualify!(add_leaf(element, spelled, nil, doc,
                                      xsi_nil: placeholder == :xsi_nil,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                    next
                  end

                  return nil if complement_merge_required?(item)

                  # Class-keyed memo — see #build's nested case (#1359).
                  child_plan = nested_child_plan(
                    nested_plans_for(plan), item.class, reg,
                    plan[:rows][row_index]&.[](5) || attr.type(reg)
                  )
                  unless child_plan
                    return nil unless serialize_deferred_value?(
                      element, instance, row_rule, attr, item, doc, reg,
                      ns_ctx, scope, plan, element_ns_class, escape_entities
                    )

                    next
                  end

                  child_ns = nested_child_ns(child_plan, row_ns, inherited_ns,
                                             plan[:tree][:ns], row_rule)
                  own_ns = child_ns.equal?(child_plan[:tree][:ns])
                  child_ns = ns_ctx.nested_form(item, child_plan) if ns_ctx && own_ns
                  child_ns = ns_ctx.row_form(object.name, child_ns) if ns_ctx
                  return nil if unspellable_child_ns?(child_ns, child_plan)

                  child = create_child(element, spell(ns_ctx, object.name, child_ns))
                  # A child model's own namespace (reached over the row's
                  # bare match form) is not the row's blank spelling.
                  spelling_form = child_ns
                  child_scope = subtree_scope(
                    scope,
                    qualify!(child, spelling_form, own_ns ? false : blank,
                             scope, ns_ctx),
                  )
                  child_scope = scope_with_element_form(
                    child_scope,
                    child_scope_form(scope, child_scope, spelling_form,
                                     child_plan[:mapping]&.namespace_class,
                                     ns_ctx),
                  )
                  child_ns = child_effective_ns_class(
                    child_plan, row_rule, element_ns_class
                  )
                  if ordered_walk?(child_plan, item)
                    return nil unless build_ordered(child, item, child_plan,
                                                    doc, reg, ns_ctx, child_ns,
                                                    scope: child_scope,
                                                    escape_entities: escape_entities,
                                                    element_ns_class: child_ns)
                  else
                    build(child, item, child_plan, doc, reg, ns_ctx, child_ns,
                          scope: child_scope,
                          escape_entities: escape_entities,
                          element_ns_class: child_ns) || return
                  end
                when :raw
                  # One captured fragment per order entry — the
                  # interpretive walk's per-value raw injection. A
                  # collection's fragments were injected whole at the
                  # first entry (the rest arriving as a Ruby array
                  # spelling).
                  items = value.is_a?(::Array) ? value : [value]
                  index = element_indices[dispatch_key]
                  next unless index < items.length

                  element_indices[dispatch_key] += 1
                  raw = items[index]
                  append_raw_fragment(element, raw.to_s, doc) unless
                    raw.nil? || raw.to_s.empty?
                when :child_deferred
                  # One deferred child subtree per order entry (the walk
                  # consumes collection items as it goes, like :nested).
                  # A nil/empty value emits its value_map placeholder
                  # leaf once at the first order slot, like the nested
                  # branch above.
                  if attr.collection?
                    index = element_indices[dispatch_key]
                    if index < ValueItems.item_count(value)
                      element_indices[dispatch_key] += 1
                      item = ValueItems.item_at(value, index)
                      next if item.nil? && nil_omitted?(row_rule)

                      return nil unless serialize_deferred_value?(
                        element, instance, row_rule, attr, [item], doc, reg,
                        ns_ctx, scope, plan, element_ns_class, escape_entities
                      )
                    elsif index.zero? &&
                        (placeholder = placeholder_for(row_rule, value))
                      element_indices[dispatch_key] += 1
                      qualify!(add_leaf(element, spelled, nil, doc,
                                        attrs: row_rule.when_attribute,
                                        xsi_nil: placeholder == :xsi_nil,
                                        escape_entities: escape_entities),
                               row_ns, blank, scope, ns_ctx)
                    end
                  elsif value.nil? || ValueItems.item_count(value).zero?
                    placeholder = placeholder_for(row_rule, value)
                    next unless placeholder

                    element_indices[dispatch_key] += 1
                    qualify!(add_leaf(element, spelled, nil, doc,
                                      attrs: row_rule.when_attribute,
                                      xsi_nil: placeholder == :xsi_nil,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                  else
                    element_indices[dispatch_key] += 1
                    return nil unless serialize_deferred_value?(
                      element, instance, row_rule, attr, value, doc, reg,
                      ns_ctx, scope, plan, element_ns_class, escape_entities
                    )
                  end
                when :scalar
                  next unless render_value?(row_rule, value, instance,
                                            delegate)

                  placeholder = placeholder_for(row_rule, value)
                  next if placeholder.nil? && value.nil?

                  element_indices[dispatch_key] += 1
                  if placeholder
                    qualify!(add_leaf(element, spelled, nil, doc,
                                      xsi_nil: placeholder == :xsi_nil,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                  else
                    qualify!(add_leaf(element, spelled,
                                      scalar_text(value, attr, reg), doc,
                                      cdata: row_rule.cdata,
                                      escape_entities: escape_entities),
                             row_ns, blank, scope, ns_ctx)
                  end
                end
              end
            end
            return nil if !fallback_rules.empty? &&
              !emit_uncovered_values(element, instance, plan, fallback_rules,
                                     doc, reg, ns_ctx, inherited_ns,
                                     scope: scope,
                                     escape_entities: escape_entities,
                                     element_ns_class: element_ns_class)

            true
          end

          # The (URI, local) dispatch key an order entry resolves to.
          # A uniquely-named row absorbs the entry at any qualification
          # (the interpretive matcher's lenient binding — order entries
          # written by consumers carry no namespace). Contested names
          # dispatch strictly by (URI, local), falling back to URI-less
          # rows. Order entries may carry names with no mapped row (the
          # parse records every child in document order); the layout
          # cache kills its default proc to stay mutation-free, so a
          # miss reads nil.
          def dispatch_key_for(object, rows_by_name, name_keys)
            keys = name_keys[object.name]
            if keys&.length == 1
              keys.first
            else
              key = [object.namespace_uri, object.name]
              rows_by_name[key] ? key : [nil, object.name]
            end
          end

          def order_entry?(object)
            RECONCILER.order_entry?(object)
          end

          # Whether two element rows share a wire name and at least one
          # of them is a `when_attribute` partition (lutaml-model#88).
          # The ordered walks key rows by (URI, local) name alone, so
          # such rows would share one dispatch slot and every entry would
          # replay through the same row. The interpretive OrderedApplier
          # routes them by each entry's recorded attributes; the ordered
          # walks return nil (the interpretive fallback) instead.
          def shared_name_partition?(plan)
            return plan[:shared_name_partition] if
              plan.key?(:shared_name_partition)

            named = plan[:rows].filter_map { |rule, *| rule if rule.name }
            plan[:shared_name_partition] =
              named.group_by { |rule| rule.name.to_s }.any? do |_, rules|
                rules.length > 1 && rules.any?(&:when_attribute?)
              end
          end

          # Whether the parsed source declared anything the plan's own
          # namespaces do not cover — an extra vocabulary on the root, or
          # a second prefix for a declared namespace. The ops layout
          # cannot spell those; the DOM lane re-declares them (the
          # interpretive writer's stored-plan behavior).
          def stored_declarations_uncovered?(plan, instance)
            return false unless instance.is_a?(::Lutaml::Model::Serialize)

            stored = instance.import_declaration_plan
            return false unless stored.is_a?(Lutaml::Xml::DeclarationPlan) &&
              stored.root_node.is_a?(Lutaml::Xml::DeclarationPlan::ElementNode)

            declared = stored.root_node.hoisted_declarations
            return false if declared.empty?

            uris = declared_uris(plan)
            declared.values.uniq.size != declared.size ||
              declared.values.any? { |uri| !uris.include?(uri) }
          end

          # The namespace URIs the plan's emission declares on its root.
          def declared_uris(plan)
            plan[:declared_uris] ||= tree_uris(plan[:tree], {}).freeze
          end

          # Exact namespaces a plan tree can reach on the serializer's
          # plan-collect check (nested child plans only). Cached on the
          # plan: a repeated serialization of the same plan class checks
          # the same list against its freshly declared forms.
          def collect_tree_uris(plan)
            plan[:collect_uris] ||= begin
              uris = {}
              collect_tree_uris_walk(plan[:tree], uris)
              uris.freeze
            end
          end

          def collect_tree_forms(plan)
            plan[:collect_forms] ||= collect_tree_uris(plan).keys.map do |uri|
              { exact: uri }.freeze
            end.freeze
          end

          def collect_tree_uris_walk(tree, uris)
            collect_uri = lambda do |ns|
              uris[ns[:exact]] = true if ns.is_a?(::Hash) && ns[:exact]
            end
            collect_uri.call(tree[:ns])
            (tree[:attributes] || []).each { |a| collect_uri.call(a[:ns]) }
            (tree[:children] || []).each do |row|
              collect_uri.call(row[:ns]) if row[:ns].is_a?(::Hash)
              if row[:kind] == :nested && row[:plan]
                collect_tree_uris_walk(row[:plan], uris)
              end
            end
          end

          def tree_uris(tree, uris)
            collect_uri = lambda do |ns|
              uris[ns[:exact]] = true if ns.is_a?(::Hash) && ns[:exact]
            end
            collect_uri.call(tree[:ns])
            (tree[:attributes] || []).each { |a| collect_uri.call(a[:ns]) }
            (tree[:children] || []).each do |row|
              collect_uri.call(row[:ns])
              tree_uris(row[:plan], uris) if row[:plan]
            end
            uris
          end

          # Whether an instance serializes through the ordered walk: an
          # ordered/mixed plan, or an instance carrying a programmatically
          # tracked element_order (the order-tracker pattern, lutaml
          # #977) whatever its mapping declares. A parse-built record on
          # an unordered plan does not reroute — sequence validation reads
          # it, and the interpretive writer emits mapping order there. The
          # plan lane's parse-built record is PlanOrder.build's frozen
          # array; a tracked one is mutable (entries are appended).
          def ordered_walk?(plan, instance)
            return true if plan[:ordered]
            return false unless instance.is_a?(::Lutaml::Model::Serialize)

            order = instance.element_order
            !order.nil? && !order.empty? && !order.frozen?
          end

          # [attribute name, serialized name] -> CompiledRule for one
          # transformation, identity-keyed by its frozen rule array.
          def compiled_rule_index_cache
            if Lutaml::Context.main?
              COMPILED_RULE_INDEX
            else
              Lutaml::Context.local(:__lutaml_compiled_rule_index__,
                {}.compare_by_identity)
            end
          end

          def compiled_rule_index_for(klass, reg)
            rules = compiled_rules_for(klass, reg)
            return nil unless rules

            cache = compiled_rule_index_cache
            cache[rules] ||= rules.each_with_object({}) do |r, h|
              h[[r.attribute_name, r.serialized_name.to_s]] ||= r
            end
          end

          # Whether the parse-built order leaves a row's value
          # unemitted. Consumed entries are counted per dispatch key
          # exactly as the walk dispatches them; a shortfall then goes
          # to the reconciler's own expected count, which knows the
          # default and derived exemptions (a parsed default is never
          # a deficit).
          def order_uncovered?(instance, plan, rows_by_name, name_keys,
                               order, reg)
            consumed = ::Hash.new(0)
            order.each do |object|
              next unless object.respond_to?(:type) && object.type == "Element"

              name = object.name
              keys = name_keys[name]
              next unless keys

              key = if keys.length == 1
                      keys.first
                    else
                      uri_key = [object.namespace_uri, name]
                      rows_by_name.key?(uri_key) ? uri_key : [nil, name]
                    end
              consumed[key] += 1 if rows_by_name.key?(key)
            end
            compiled = nil
            rows_by_name.each do |key, (rule, attr, kind, _spelling, delegate, _ns, _row_index, skip_untouched)|
              next unless PLACEHOLDER_KINDS.include?(kind)

              consumed_count = consumed[key]
              # A non-collection row emits at most one element; when the
              # order already carries one, no deficit is possible.
              next if consumed_count >= 1 && attr && !attr.collection?
              # A parsed instance leaves an attribute absent from its
              # source without an ivar; such a defaultless plain row
              # reads nil/empty (an in-place collection growth
              # materializes the ivar), so it cannot leave a value
              # uncovered.
              next if skip_untouched &&
                instance.lutaml_attribute_untouched?(attr.name)

              value = value_of(instance, attr, delegate)
              next if emission_count(rule, attr, kind, value) <= consumed_count

              compiled ||= compiled_rule_index_for(model_class_for(plan, instance),
                                                   reg)
              compiled_rule = compiled &&
                compiled[[attr.name, rule.name.to_s]]
              next unless compiled_rule

              return true if RECONCILER.expected_element_count(compiled_rule,
                                                               instance) > consumed_count
            end
            false
          end

          # How many entries the walk emits for a row's current value:
          # one per item, or the single leaf a nil/empty value renders
          # under its policy.
          def emission_count(rule, attr, kind, value)
            return 0 unless PLACEHOLDER_KINDS.include?(kind)

            if value.nil? || ::Lutaml::Model::Utils.uninitialized?(value) ||
                ::Lutaml::Model::Utils.empty?(value)
              return 1 if placeholder_for(rule, value)
              return 0 if value.nil?
              return 1 unless attr.collection?

              return ValueItems.item_count(value)
            end
            return 1 unless attr.collection?

            ValueItems.item_count(value)
          end

          # OrderReconciler fallback: element rules the reconciled order
          # could not place but that still hold a value — emit them
          # appended, the ordinary way (the interpretive
          # apply_remaining_rules contract for the plan row model).
          def emit_uncovered_values(element, instance, plan, fallback, doc,
                                    reg, ns_ctx, inherited_ns, scope: nil,
                                    escape_entities: false,
                                    element_ns_class: nil)
            by_attr = {}
            plan[:rows].each { |row| by_attr[row[1].name] ||= row if row[1] }
            ns_index = ns_ctx && ns_index_for(plan)
            fallback.each do |compiled_rule|
              entry = by_attr[compiled_rule.attribute_name]
              next unless entry

              # The fallback speaks CompiledRule; the wire name, the
              # render policy and the cdata flag ride the plan's own row.
              row_rule, attr, kind, spelling, delegate, row_type = entry
              value = value_of(instance, attr, delegate)
              next unless render_value?(row_rule, value, instance, delegate)

              name = row_name(row_rule, spelling)
              row_ns = (ns_index && ns_index[name]) || inherited_ns
              blank = row_blank?(row_rule, row_ns, scope)
              ns_form = spelled_form(row_ns, inherited_ns, plan)
              ns_form = ns_ctx.row_form(name, ns_form) if ns_ctx
              spelled = spell(ns_ctx, name, ns_form)
              placeholder = placeholder_for(row_rule, value)
              if placeholder
                qualify!(add_leaf(element, spelled, nil, doc,
                                  xsi_nil: placeholder == :xsi_nil,
                                  escape_entities: escape_entities),
                         ns_form, blank, scope, ns_ctx)
                next
              end

              ValueItems.each_item(value) do |item|
                next if item.nil? && nil_omitted?(row_rule)

                case kind
                when :collection_native, :collection_cb, :scalar
                  qualify!(add_leaf(element, spelled,
                                    scalar_text(item, attr, reg), doc,
                                    attrs: row_rule.when_attribute,
                                    cdata: row_rule.cdata,
                                    escape_entities: escape_entities),
                           ns_form, blank, scope, ns_ctx)
                when :nested, :ordered_deferred
                  next if item.nil?
                  return false if complement_merge_required?(item)

                  # Class-keyed memo — see #build's nested case (#1359).
                  child_plan = nested_child_plan(nested_plans_for(plan),
                                                 item.class, reg,
                                                 row_type || attr.type(reg))
                  return false unless child_plan

                  child_ns = nested_child_ns(child_plan, ns_form, inherited_ns,
                                             plan[:tree][:ns], row_rule)
                  own_ns = child_ns.equal?(child_plan[:tree][:ns])
                  child_ns = ns_ctx.nested_form(item, child_plan) if ns_ctx && own_ns
                  child_ns = ns_ctx.row_form(name, child_ns) if ns_ctx
                  return false if unspellable_child_ns?(child_ns, child_plan)

                  child = create_child(element, 
                    spell(ns_ctx, name, child_ns))
                  spelling_form = child_ns
                  child_scope = subtree_scope(
                    scope, qualify!(child, spelling_form, own_ns ? false : blank,
                                    scope, ns_ctx)
                  )
                  child_scope = scope_with_element_form(
                    child_scope,
                    child_scope_form(scope, child_scope, spelling_form,
                                     child_plan[:mapping]&.namespace_class,
                                     ns_ctx),
                  )
                  child_element_ns = child_effective_ns_class(
                    child_plan, row_rule, element_ns_class
                  )
                  if ordered_walk?(child_plan, item)
                    return nil unless build_ordered(child, item, child_plan,
                                                    doc, reg, ns_ctx, child_ns,
                                                    scope: child_scope,
                                                    escape_entities: escape_entities,
                                                    element_ns_class: child_element_ns)
                  else
                    built = build(child, item, child_plan, doc, reg, ns_ctx,
                                  child_ns, scope: child_scope,
                                            escape_entities: escape_entities,
                                            element_ns_class: child_element_ns)
                    return nil unless built
                  end
                when :child_deferred
                  return false unless serialize_deferred_value?(
                    element, instance, row_rule, attr,
                    attr.collection? ? [item] : item, doc, reg,
                    ns_ctx, scope, plan, element_ns_class, escape_entities
                  )
                end
              end
            end
            true
          end

          # The model class the plan was compiled for. A delegated
          # `model` instance (a plain data class bound through the
          # class-level mapper) is not an instance of the declaring
          # Serializable class, so rule and transformation lookups use
          # the plan's class.
          def model_class_for(plan, instance)
            plan[:model_class] || instance.class
          end

          # Whether a nested value carries unmodeled residue that the
          # interpretive serializers merge through ComplementSupport:
          # the plan lanes have no complement merge and hand the whole
          # document to the interpretive writer.
          def complement_merge_required?(item)
            return false unless item.respond_to?(:complement)

            item.complement&.merge_required?
          end
          public :complement_merge_required?

          def compiled_rules_for(klass, reg)
            return nil unless klass.respond_to?(:transformation_for)

            klass.transformation_for(:xml, reg)&.compiled_rules
          end

          # The namespace class of a nested plan element as the
          # interpretive transformation leaves it: the child mapping's
          # namespace, cleared when an explicitly :unqualified parent
          # form swallows an element in the same namespace.
          def child_effective_ns_class(child_plan, rule, parent_ns_class)
            child_mapping = if child_plan
                              child_plan[:mapping]
                            end
            ns = child_mapping&.namespace_class
            parent_form = if parent_ns_class&.element_form_default_set?
                            parent_ns_class.element_form_default
                          end
            if rule.form != :qualified && parent_form == :unqualified &&
                parent_ns_class && ns == parent_ns_class
              return nil
            end

            # A namespace-less child model inherits the enclosing model's
            # namespace context: its element form (and any deferred row's
            # effective element_form_default) is the parent's, matching
            # the interpretive writer's traversal.
            ns || parent_ns_class
          end

          # -- child_deferred serialization -----------------------------

          # Serialize a plan-less child subtree for one deferred row.
          # The interpretive transformation builds the child elements
          # through the parent's own compiled element rule (element name,
          # namespace, form, collection/nil handling and nested
          # transformation all come from the interpretive machinery), and
          # the resulting XmlElement subtree is rendered into the plan
          # document under this element's namespace scope. Returns false
          # when the row cannot be served (the caller falls back to the
          # interpretive writer for the whole model).
          def serialize_deferred_value?(element, instance, rule, attr, value,
                                       doc, reg, ns_ctx, scope, plan,
                                       element_ns_class, escape_entities)
            model_class = model_class_for(plan, instance)
            compiled = compiled_rule_for_deferred(model_class, rule, attr, reg)
            return false unless compiled
            # A custom `to:` method writes through the parent element
            # directly; the interpretive writer owns that shape.
            return false if compiled.custom_methods[:to]

            if compiled.value_transformer
              value = compiled.transform_value(value, :export)
            end
            transformation = if model_class.respond_to?(:transformation_for)
                               model_class.transformation_for(:xml, reg)
                             end
            return false unless transformation.is_a?(::Lutaml::Xml::Transformation)

            dummy = deferred_parent_element(instance, plan, element_ns_class)
            transformation.apply_element_rule(
              dummy, compiled, value, { current_model: instance },
              model_class, reg, reg
            )
            items = ValueItems.items(value)
            root_klass = deferred_root_class(items, attr, reg)
            parent_form = if scope
                            scope.element_form
                          else
                            deferred_effective_form(element_ns_class)
                          end
            render_deferred_children?(
              dummy.children, element, doc, ns_ctx, scope, reg,
              escape_entities, parent_form,
              items, root_klass
            )
          end

          def deferred_root_class(items, attr, reg)
            classes = items.filter_map do |item|
              item.class if item.is_a?(::Lutaml::Model::Serialize)
            end.uniq
            return classes.first if classes.length == 1

            type = begin
              attr.type(reg)
            rescue StandardError
              nil
            end
            type.is_a?(Class) ? type : nil
          end

          def compiled_rule_for_deferred(model_class, rule, attr, reg)
            rules = compiled_rules_for(model_class, reg)
            return nil unless rules

            name = rule.name.to_s
            candidates = rules.select do |cr|
              cr.option(:mapping_type) == :element &&
                cr.attribute_name == attr.name &&
                cr.serialized_name == name
            end
            return candidates.first if candidates.length <= 1

            candidates.find do |cr|
              cr.options[:delegate_from] == rule.delegate &&
                cr.form == rule.form &&
                cr.option(:when_attribute) == rule.when_attribute
            end || candidates.first
          end

          def deferred_parent_element(instance, plan, element_ns_class)
            dummy = ::Lutaml::Xml::DataModel::XmlElement.new(
              plan[:tree][:name].to_s, element_ns_class
            )
            if instance.respond_to?(:xml_namespace_prefix)
              prefix = instance.xml_namespace_prefix
              dummy.xml_namespace_prefix = prefix if prefix && !prefix.empty?
            end
            dummy
          end

          # The parent's effective element_form_default, matching the
          # interpretive DeclarationPlanner's default_ns_element_form_default
          # propagation: an explicit value on the parent model's namespace,
          # else nil (the implicit default: namespace-less children opt out
          # of an in-scope default namespace).
          def deferred_effective_form(ns_class)
            return nil unless ns_class&.element_form_default_set?

            ns_class.element_form_default
          end

          # The effective form the interpreter propagates to a deferred
          # element's children: an explicit element_form_default on the
          # element's own namespace applies when that namespace is the
          # default in scope; otherwise the parent's effective form stands.
          def deferred_child_form(ns_class, parent_scope, child_scope,
                                  parent_form)
            if ns_class&.element_form_default_set? &&
                child_scope.default == ns_class.uri.to_s &&
                parent_scope&.default != ns_class.uri.to_s
              ns_class.element_form_default
            else
              parent_form
            end
          end

          def render_deferred_children?(children, parent_node, doc, ns_ctx,
                                        scope, reg, escape_entities,
                                        parent_form, root_items = nil,
                                        root_klass = nil)
            elements = children.grep(::Lutaml::Xml::DataModel::XmlElement)
            items = root_items if root_items && root_items.length == elements.length
            elements.each_with_index do |child, index|
              item = items && items[index]
              klass = (item.class if item.is_a?(::Lutaml::Model::Serialize)) ||
                root_klass
              return false unless render_deferred_element?(
                child, parent_node, doc, ns_ctx, scope, reg,
                escape_entities, parent_form, item, klass
              )
            end
            true
          end

          def render_deferred_element?(xml_element, parent_node, doc, ns_ctx,
                                      scope, reg, escape_entities,
                                      parent_form, item = nil,
                                      klass = nil)
            ns_class = xml_element.namespace_class
            block = ns_class.nil?
            form = if block
                     :none
                   elsif ns_ctx
                     ns_ctx.deferred_form(item, klass, xml_element)
                   else
                     deferred_namespace_form(xml_element, ns_class)
                   end
            return false if form.nil?

            name = xml_element.name.to_s
            form = ns_ctx.row_form(name, form) if ns_ctx
            node = create_child(parent_node, spell(ns_ctx, name, form))
            if block
              blank = xml_element.needs_xmlns_blank ||
                (parent_form.nil? && !scope.default.nil?)
              changed = blank ? qualify!(node, :none, true, scope, ns_ctx) : nil
              local = write_deferred_attributes(node, xml_element, ns_ctx,
                                                changed || scope)
              write_deferred_xsi_nil(node, xml_element, doc)
              child_scope = deferred_child_scope(scope, changed, local)
              child_form = parent_form
            else
              changed = qualify!(node, form, false, scope, ns_ctx)
              local = write_deferred_attributes(node, xml_element, ns_ctx,
                                                changed || scope)
              write_deferred_xsi_nil(node, xml_element, doc)
              merged = deferred_scope_with_prefixes(changed || scope, local)
              child_scope = subtree_scope(
                scope, merged.equal?(scope) ? nil : merged
              )
              child_form = deferred_child_form(ns_class, scope, child_scope,
                                               parent_form)
            end
            render_deferred_content?(
              xml_element, node, doc, ns_ctx, child_scope, reg,
              escape_entities, child_form
            )
          end

          def deferred_namespace_form(xml_element, ns_class)
            uri = ns_class.uri.to_s
            prefix = xml_element.xml_namespace_prefix
            prefix = nil if prefix.to_s.empty?
            prefix ||= ns_class.prefix_default
            prefix = prefix.to_s.empty? ? nil : prefix.to_s
            if xml_element.form == :unqualified
              { exact: uri, prefix: nil, nested: true }
            elsif xml_element.form == :qualified
              { exact: uri, prefix: prefix, nested: true }
            else
              { exact: uri, prefix: prefix }
            end
          end

          def deferred_scope_with_prefixes(scope, prefixes)
            return scope if prefixes.nil? || prefixes.empty?

            BlankScope.new(
              scope.root_default, scope.blank, scope.pretty,
              default: scope.default,
              prefixes: scope.prefixes.merge(prefixes),
              element_form: scope.element_form
            )
          end

          def deferred_child_scope(scope, changed, prefixes)
            base = changed || scope
            merged = deferred_scope_with_prefixes(base, prefixes)
            subtree_scope(scope, merged.equal?(scope) ? nil : merged)
          end

          def write_deferred_xsi_nil(node, xml_element, doc)
            return unless xml_element.xsi_nil

            set_attribute(node, "xsi:nil", "true")
            declare_xsi_prefix(doc)
          end

          def write_deferred_attributes(node, xml_element, ns_ctx, scope)
            pairs, local = deferred_attribute_pairs(xml_element, ns_ctx, scope)
            local&.each { |prefix, uri| node.add_namespace_definition(prefix, uri) }
            pairs.each { |name, value| set_attribute(node, name, value) }
            local
          end

          def deferred_attribute_pairs(xml_element, ns_ctx, scope)
            prefixes = scope.prefixes
            pairs = []
            local = nil
            element_ns = xml_element.namespace_class
            xml_element.attributes.each do |attr|
              name = attr.name.to_s
              attr_ns = attr.namespace_class
              if attr_ns.nil?
                if element_ns && !name.include?(":") &&
                    !name.start_with?("xmlns", "xsi:", "xml:") &&
                    element_ns.attribute_form_default == :qualified &&
                    !element_ns.prefix_default.to_s.empty?
                  prefix = element_ns.prefix_default.to_s
                  uri = element_ns.uri.to_s
                  if (prefixes[prefix] || local&.[](prefix)) != uri
                    (local ||= {})[prefix] = uri
                  end
                  pairs << ["#{prefix}:#{name}", attr.value.to_s]
                else
                  pairs << [name, attr.value.to_s]
                end
                next
              end
              uri = attr_ns.uri.to_s
              if name.include?(":")
                pairs << [name, attr.value.to_s]
                next
              end
              if uri == XML_NAMESPACE_URI
                pairs << ["xml:#{name}", attr.value.to_s]
                next
              end
              prefix = ns_ctx&.prefix_for(uri) ||
                attr_ns.prefix_default
              prefix = prefix.to_s.empty? ? nil : prefix.to_s
              bound = prefix && (prefixes[prefix] || local&.[](prefix))
              if prefix.nil? || (bound && bound != uri)
                prefix = existing_prefix_for(prefixes, local, uri) ||
                  generated_prefix(prefixes, local)
                bound = prefixes[prefix] || local&.[](prefix)
              end
              if bound != uri
                (local ||= {})[prefix] = uri
              end
              pairs << ["#{prefix}:#{name}", attr.value.to_s]
            end
            [pairs, local]
          end

          def existing_prefix_for(prefixes, local, uri)
            prefixes.each { |p, u| return p if u == uri }
            local&.each { |p, u| return p if u == uri }
            nil
          end

          def generated_prefix(prefixes, local)
            index = 0
            loop do
              candidate = "ns#{index}"
              unless prefixes.key?(candidate) || local&.key?(candidate)
                return candidate
              end

              index += 1
            end
          end

          def render_deferred_content?(xml_element, node, doc, ns_ctx,
                                       child_scope, reg, escape_entities,
                                       this_form)
            raw = xml_element.raw_content
            if raw && !raw.to_s.empty?
              if xml_element.children.empty?
                append_raw_fragment(node, raw.to_s, doc)
                return true
              end

              tail_raw = raw.to_s
            end
            xml_element.children.each do |child|
              case child
              when ::Lutaml::Xml::DataModel::XmlElement
                return false unless render_deferred_element?(
                  child, node, doc, ns_ctx, child_scope, reg,
                  escape_entities, this_form
                )
              when ::Lutaml::Xml::DataModel::XmlComment
                node.add_child(doc.create_comment(child.content.to_s))
              when ::Lutaml::Xml::DataModel::XmlRawFragment
                append_raw_fragment(node, child.content, doc)
              when ::String
                if xml_element.cdata
                  node.add_child(doc.create_cdata(child))
                else
                  append_text(node, child, doc, cdata: false,
                                                escape_entities: escape_entities)
                end
              end
            end
            append_raw_fragment(node, tail_raw, doc) if tail_raw
            return true unless xml_element.text_content

            text = xml_element.text_content.to_s
            if xml_element.cdata
              node.add_child(doc.create_cdata(text))
            else
              append_text(node, text, doc, cdata: false,
                                           escape_entities: escape_entities)
            end
            true
          end

          # Raw fragment adoption mirroring the interpretive writer's
          # Builder#add_xml_fragment: the fragment is parsed through a
          # moxml context (entity references become EntityReference
          # nodes, comments/CDATA survive, malformed markup falls back
          # to literal text) and its top-level nodes are copied into
          # the plan document as leptris nodes.
          #
          # Named entity references are copied as moxml's marker text
          # rather than leptris entity nodes: the leptris document
          # serializer indents an element whose only child is a native
          # EntityReference node, while marker text stays inline and
          # #finalize restores the `&name;` spelling (matching the
          # interpretive raw-fragment adoption). Attribute values read
          # raw_value so a named entity in a raw attribute keeps its
          # marker instead of being re-escaped to `&amp;name;`.
          def append_raw_fragment(node, content, doc)
            return if content.nil? || content.empty?

            Lutaml::Xml.configure_moxml!
            content = content.to_s unless content.is_a?(::String)
            parsed = raw_fragment_context.parse(
              "<fragment>#{content}</fragment>",
            )
            parsed.root&.children&.each do |child|
              append_fragment_node(node, child, doc)
            end
          rescue ::Moxml::ParseError
            node.add_child(doc.create_text_node(content.to_s))
          end

          def append_fragment_node(parent, child, doc)
            case child
            when ::Moxml::EntityReference
              parent.add_child(
                doc.create_text_node(
                  ::Moxml.preprocess_entities("&#{child.name};"),
                ),
              )
            when ::Moxml::Cdata
              parent.add_child(doc.create_cdata(child.content.to_s))
            when ::Moxml::Comment
              parent.add_child(doc.create_comment(child.content.to_s))
            when ::Moxml::Text
              parent.add_child(doc.create_text_node(child.content.to_s))
            when ::Moxml::ProcessingInstruction
              parent.add_child(
                doc.create_processing_instruction(child.target.to_s,
                                                  child.content.to_s),
              )
            else
              element = doc.create_element(fragment_element_name(child))
              child.namespace_definitions.each do |ns|
                element.add_namespace_definition(ns.prefix, ns.href)
              end
              child.attributes.each do |attr|
                set_attribute(element, attr.qualified_name.to_s,
                              attr.raw_value.to_s)
              end
              child.children.each { |grand| append_fragment_node(element, grand, doc) }
              parent.add_child(element)
            end
          end

          # The element wrapper's wire name: moxml's expanded_name drops
          # an unbound prefix (a raw fragment may spell a prefix declared
          # on an ancestor outside the fragment), while the leptris
          # binding retains the parsed spelling.
          def fragment_element_name(child)
            binding = ::Moxml::Adapter::Leptris.to_binding(child.native)
            name = binding.name.to_s
            return name unless name.empty?

            child.expanded_name.to_s
          rescue StandardError
            child.expanded_name.to_s
          end

          # Attributes in document order when the instance recorded it
          # (parsed models), else plan row order.
          def write_attributes(element, instance, plan, reg = nil,
                               ns_ctx = nil)
            # Plain `model` instances may not carry the XML face accessors
            # (a runtime capability installed by the serialization hooks);
            # the capability check mirrors should_use_element_order? (#1232).
            recorded = instance.respond_to?(:attribute_order) &&
              instance.attribute_order
            attr_prefixes = attr_prefixes_for(plan, ns_ctx)
            if recorded && !recorded.empty?
              by_name = attr_rows_by_name_for(plan)
              recorded.each do |name|
                write_attribute(element, instance, name, by_name[name],
                                reg, attr_prefixes && attr_prefixes[name])
              end
              attr_row_names_for(plan).each do |name|
                next if recorded.include?(name)

                write_attribute(element, instance, name, by_name[name],
                                reg, attr_prefixes && attr_prefixes[name])
              end
            else
              attr_row_entries_for(plan).each do |name, entry|
                write_attribute(element, instance, name, entry, reg,
                                attr_prefixes && attr_prefixes[name])
              end
            end
            write_all_attributes(element, instance, plan)
          end

          # The spelled prefix for each of the plan's attribute rows
          # under this emission's namespace context. Both inputs are
          # static per emission (the plan's attribute rows and the
          # context's hoisted bindings), so the map is built once per
          # (plan, context) instead of once per element.
          def attr_prefixes_for(plan, ns_ctx)
            return nil unless ns_ctx
            return nil if (plan[:tree][:attributes] || []).empty?

            ns_ctx.attr_prefixes_for(plan) do
              plan[:tree][:attributes].each_with_object({}) do |a, h|
                form = a[:ns].is_a?(Hash) ? a[:ns] : nil
                # Namespaced attributes always spell prefixed (W3C:
                # attributes cannot use the default namespace) — the
                # interpretive writer emits the type namespace's own
                # prefix even when the element hoists the same URI as
                # the default namespace (updateFields w:val under
                # xmlns="...").
                h[a[:name]] =
                  if form
                    form[:prefix] || ns_ctx.prefix_for(form[:exact])
                  end
              end
            end
          end

          # The wildcard attribute family emits after the mapped
          # attributes (#1031): the remainder's insertion order, bare
          # spellings — the interpretive
          # apply_all_attributes_mappings contract.
          def write_all_attributes(element, instance, plan)
            rule = plan[:all_attributes_rule]
            return unless rule

            value = instance.public_send(rule.to)
            return if value.nil? || !value.is_a?(::Hash)

            value.each do |name, attr_value|
              next if attr_value.nil?

              set_attribute(element, name.to_s, attr_value.to_s)
            end
          end

          # Create+attach a child element. The native wrapped face mints
          # the wrapper and applies any attributes in one C call; older
          # bindings fall back to the per-call chain.
          def create_child(element, name, attributes = nil)
            if defined?(::Leptris::XML::NATIVE_FAST) &&
                ::Leptris::XML::Native.respond_to?(
                  :create_element_with_attrs_wrapped,
                )
              flat = if attributes.nil? || attributes.empty?
                       EMPTY_ATTRIBUTES
                     else
                       attributes.flat_map { |k, v| [k.to_s, v.to_s] }
                     end
              child = ::Leptris::XML::Native.create_element_with_attrs_wrapped(
                element.document, element.c_address, name.to_s, flat
              )
              return child unless child.nil?
            end

            child = element.create_child(name)
            attributes&.each { |k, v| set_attribute(child, k, v) }
            child
          end

          # Attribute write on the freshly built tree. The plan lane
          # never reads an attribute back after writing it, so the
          # wrapper's read-back memo seeding is dead work here; the
          # native C-bound write runs the same gates and version bump.
          def set_attribute(element, name, value)
            name = name.to_s
            value = value.to_s
            if defined?(::Leptris::XML::NATIVE_FAST)
              ::Leptris::XML::Native.set_binding_attribute(
                element.document, element.c_address, name, value
              )
            else
              element.set_attribute(name, value)
            end
          end

          def write_attribute(element, instance, name, entry, reg = nil,
                              prefix = nil)
            return unless entry

            rule, attr, delegate = entry
            value = value_of(instance, attr, delegate)
            return if value.nil?
            return unless render_value?(rule, value, instance, delegate)

            value = attribute_list_value(value, rule)
            spelled = prefix ? "#{prefix}:#{name}" : name
            set_attribute(element, spelled,
                                  scalar_text(value, attr, reg || register).to_s)
          end

          # Match the interpretive writer: list mappings consume the array
          # before the attribute's type serializes it to XML text.
          def attribute_list_value(value, rule)
            return value unless value.is_a?(Array)

            if rule.as_list && rule.as_list[:export]
              rule.as_list[:export].call(value)
            elsif rule.delimiter
              value.join(rule.delimiter)
            else
              value
            end
          end
          public :attribute_list_value

          # Partition rows (#88) re-emit their discriminator: the wire
          # element carries the when_attribute pairs so the round trip
          # re-routes to the same attribute on reparse.
          # A nested child's namespace form. A row spelled :unqualified wins
          # over the child plan's own namespace: under a parent whose
          # elementFormDefault is not :qualified, locally declared
          # elements stay bare even when the child model declares the
          # namespace (the interpretive writer's determine_element_namespace
          # scope). Except under a NAMESPACE-LESS parent: there the compiler
          # binds the row :unqualified as the walk's match form only (bare,
          # or an inherited default xmlns — leptris#1560), and a child model
          # that declares a namespace still spells and declares it (the
          # interpretive priority-1 rule: the type's namespace wins). An
          # explicit `form :unqualified` rule stays bare.
          def nested_child_ns(child_plan, row_ns, inherited_ns,
                              parent_ns = nil, rule = nil)
            if %i[unqualified blank].include?(row_ns)
              if row_ns == :unqualified && parent_ns.nil? &&
                  child_plan[:tree][:ns] && !(rule && rule.form == :unqualified)
                return child_plan[:tree][:ns]
              end

              return row_ns
            end

            child_plan[:tree][:ns] || row_ns || inherited_ns
          end

          # A nested child whose plan declares a namespace form
          # (a Hash) and could not be spelled: the document takes the
          # interpretive lane. A nil form on a child plan with no
          # namespace of its own is not a failure — a locally declared
          # element under an elementFormDefault :qualified parent
          # inherits the in-scope namespace (nil is the inherit form).
          def unspellable_child_ns?(child_ns, child_plan)
            child_ns.nil? && child_plan[:tree][:ns]
          end

          # Whether a row's element is in NO namespace: :blank (see
          # blank_row?), :none (an explicit `namespace: nil` rule), or
          # an explicitly :unqualified row of a namespaced model. The
          # :unqualified match form the compiler stamps on a
          # namespace-less model's rows (leptris#1560) is not a
          # serialization opt-out: its elements inherit the in-scope
          # namespace, as the interpretive writer leaves them.
          def blank_row_form?(form)
            %i[blank none].include?(form)
          end

          # Whether the blank opt-out applies to a row in this scope. An
          # explicit :none / form :unqualified row always opts out of an
          # in-scope default namespace. A :blank row compiled from a model
          # whose namespace leaves element_form_default unset is the
          # interpreter's implicit blank: it opts out only when no explicit
          # form is in effect (an ancestor's :qualified/:unqualified
          # element_form_default propagates through the subtree).
          def row_blank?(rule, form, scope)
            return false unless blank_row_form?(form)
            return true if form == :none || rule.form == :unqualified

            scope.nil? || scope.element_form.nil?
          end

          # The effective element_form_default for a child element's
          # children: a child namespace's explicit form applies when the
          # child declares that namespace as the default on itself;
          # otherwise the enclosing effective form propagates.
          def child_scope_form(parent_scope, child_scope, form, child_ns_class,
                               ns_ctx)
            return parent_scope&.element_form unless
              child_ns_class&.element_form_default_set?
            return parent_scope&.element_form unless form.is_a?(::Hash)

            prefix = ns_ctx ? ns_ctx.spelled_prefix(form) : form[:prefix]
            return parent_scope&.element_form unless prefix.to_s.empty?

            uri = child_ns_class.uri.to_s
            return parent_scope&.element_form if parent_scope&.default == uri
            return parent_scope&.element_form unless
              child_scope&.default == uri

            child_ns_class.element_form_default
          end

          def scope_with_element_form(scope, form)
            return scope if scope.nil? || scope.element_form == form

            BlankScope.new(scope.root_default, scope.blank, scope.pretty,
                           default: scope.default, prefixes: scope.prefixes,
                           element_form: form)
          end

          # The ns form a row is spelled through: a :blank row spells
          # bare (see below); every other form is its own spelling.
          def spelled_form(form, _inherited_ns, _plan)
            return form unless form == :blank

            # A :blank row is in NO namespace — it spells bare, never
            # through the enclosing prefix (lutaml#1398): under a
            # prefixed parent the old form re-derived the hoisted
            # prefix, binding the element to the parent's URI; the
            # qualify! opt-out (xmlns="") then applies exactly when a
            # default namespace is in scope, as the interpretive writer
            # spells it. (inherited_ns/plan stay parameters of the
            # contract: the bare spelling is what the blank form means.)
            :none
          end

          # Applies the blank-namespace rule (BlankScope) to a freshly
          # created child spelled through `form`: returns the scope its
          # own children are built under when the opt-out changed it,
          # nil otherwise (callers building a subtree start it on a
          # fresh first-child slot).
          def qualify!(child, form, blank, scope, ns_ctx)
            return unless scope

            if blank
              # Bare, or spelled through a default-namespace form: the
              # child opts out, on the first such child of each parent
              # under pretty output.
              default_spelled = !form.is_a?(::Hash) ||
                (ns_ctx && ns_ctx.spelled_prefix(form).nil?)
              if default_spelled && scope.root_default && !scope.blank &&
                  !(scope.pretty && scope.done)
                child.add_namespace_definition(nil, "")
                scope.done = true
                BlankScope.new(scope.root_default, true, scope.pretty,
                               prefixes: scope.prefixes,
                               element_form: scope.element_form)
              end
            elsif form.is_a?(::Hash) && ns_ctx
              declare_on_self(child, form, scope, ns_ctx)
            end
          end

          # A child spelled in a namespace nothing in scope binds declares
          # it on itself (the interpretive writer's placement for a child
          # whose namespace differs from its parent's — the MathML island
          # under a default-namespace UnitsML root, #1342): the default
          # form when the URI is not the default in scope, the prefix form
          # when the prefix is not bound to it. The scope the child's own
          # children are built under, nil when nothing changed.
          def declare_on_self(child, form, scope, ns_ctx)
            uri = form[:exact].to_s
            return if uri.empty?

            prefix = ns_ctx.spelled_prefix(form)
            if prefix.nil?
              return if scope.default == uri

              # A namespace definition, not a bare xmlns attribute: the
              # DOM the transformed presentation passes consume resolves
              # element identity through the namespace binding (setting
              # the attribute alone leaves the island in the parent's
              # default namespace).
              child.add_namespace_definition(nil, uri)
              BlankScope.new(scope.root_default || uri, false, scope.pretty,
                             default: uri, prefixes: scope.prefixes,
                             element_form: scope.element_form)
            else
              return if scope.prefixes[prefix] == uri

              child.add_namespace_definition(prefix, uri)
              BlankScope.new(scope.root_default, false, scope.pretty,
                             default: scope.default,
                             prefixes: scope.prefixes.merge(prefix => uri),
                             element_form: scope.element_form)
            end
          end

          # The scope a nested child's subtree is built under. A fresh
          # copy isolates the subtree's opt-out marker; when nothing
          # changed, the copy is the child's only purpose — a scope with
          # no root default in scope can never have it flipped (the
          # blank branch of #qualify! keys on root_default), so sharing
          # the unchanged parent scope is observationally identical and
          # skips one BlankScope per element (round-9 audit, #1359).
          def subtree_scope(scope, changed)
            return changed if changed
            return scope if !scope.root_default && !scope.blank

            BlankScope.new(scope.root_default, scope.blank, scope.pretty,
                           default: scope.default,
                           prefixes: scope.prefixes,
                           element_form: scope.element_form)
          end

          def add_leaf(element, name, value, doc, attrs: nil, cdata: false,
                       xsi_nil: false, escape_entities: false)
            child = create_child(element, name, attrs)
            if xsi_nil
              set_attribute(child, "xsi:nil", "true")
              declare_xsi_prefix(doc)
            end
            # An uninitialized value rendered under its value_map is an
            # empty element (the interpretive serialize_value yields no
            # text for it).
            if !value.nil? && !::Lutaml::Model::Utils.uninitialized?(value)
              payload = value.to_s
              if !cdata && defined?(::Leptris::XML::NATIVE_FAST) &&
                  ::Leptris::XML::Native.respond_to?(:set_binding_text)
                payload = ::Moxml.preprocess_entities(payload) unless
                  escape_entities
                ::Leptris::XML::Native.set_binding_text(
                  child.document, child.c_address, payload
                )
              else
                append_text(child, payload, doc, cdata: cdata,
                                                 escape_entities: escape_entities)
              end
            end
            child
          end

          # xsi:nil spells the xsi prefix: the document root declares it,
          # as a parsed source's own declaration is kept (the stored
          # plan re-emits it) — a constructed tree carries none.
          def declare_xsi_prefix(doc)
            root = doc.root
            return unless root

            prefix = Lutaml::Xml::W3c::XsiNamespace.prefix_default
            return if root["xmlns:#{prefix}"] ||
              root.namespace_definitions.any? { |ns| ns.prefix == prefix }

            root.add_namespace_definition(prefix,
                                          Lutaml::Xml::W3c::XsiNamespace.uri)
          end

          # A collection row's emission (the interpretive
          # apply_collection_element contract): one leaf per item — a
          # nil item goes unrendered when the value_map omits nil — and
          # for a nil or empty value the single leaf its policy renders,
          # or nothing.
          def emit_collection(element, spelled, ns_form, blank, rule, attr,
                              value, doc, reg, scope, ns_ctx,
                              escape_entities: false)
            if ValueItems.item_count(value).zero? &&
                (placeholder = placeholder_for(rule, value))
              return qualify!(add_leaf(element, spelled, nil, doc,
                                       attrs: rule.when_attribute,
                                       xsi_nil: placeholder == :xsi_nil,
                                       escape_entities: escape_entities),
                              ns_form, blank, scope, ns_ctx)
            end

            ValueItems.each_item(value) do |item|
              next if item.nil? && nil_omitted?(rule)

              qualify!(add_leaf(element, spelled,
                                scalar_text(item, attr, reg), doc,
                                attrs: rule.when_attribute, cdata: rule.cdata,
                                escape_entities: escape_entities),
                       ns_form, blank, scope, ns_ctx)
            end
          end

          # What a nil or empty element value still renders, per the
          # rule's value_map :to (render_nil / render_empty — the
          # interpretive apply_nil_collection, apply_empty_collection
          # and apply_nil_marker contract): :xsi_nil (one leaf carrying
          # xsi:nil="true"), :blank (one bare leaf), or nil (nothing).
          def placeholder_for(rule, value)
            if value.nil?
              mode = rule.value_map(:to)[:nil]
              return :xsi_nil if mode == :nil
              return :blank if %i[blank empty].include?(mode)

              return nil
            end
            return nil unless ::Lutaml::Model::Utils.uninitialized?(value) ||
              ::Lutaml::Model::Utils.empty?(value)

            to_map = rule.value_map(:to)
            if ::Lutaml::Model::Utils.uninitialized?(value)
              # An uninitialized value its value_map renders: the
              # interpretive apply_nil_marker_for_uninitialized
              # marks xsi:nil under :nil, else emits a bare leaf.
              return to_map[:omitted] == :nil ? :xsi_nil : :blank
            end

            mode = to_map[:empty]
            return :xsi_nil if mode == :nil
            return :blank if mode == :blank

            nil
          end

          # Shared with NativeEmission's gate: the order-entry predicate,
          # the render-policy placeholder and the coverage pre-check
          # decide what the ops lane cannot serve.
          public :order_entry?, :ordered_walk?, :placeholder_for, :order_uncovered?,
                 :stored_declarations_uncovered?, :shared_name_partition?,
                 :collect_tree_uris, :collect_tree_forms

          # Whether a row's value reaches the output at all — the
          # interpretive should_skip_value? contract (RenderPolicy): an
          # uninitialized, nil, or empty value is decided by its value_map
          # keys alone; every other value by the default guard. A
          # delegated row's default guard reads the delegate object, as
          # the interpretive should_skip_delegated_value? does.
          def render_value?(rule, value, instance, delegate = nil)
            if delegate
              instance = instance.public_send(delegate)
              return false if instance.nil?
            end

            if ::Lutaml::Model::Utils.uninitialized?(value)
              to_map = rule.value_map(:to)
              return !(to_map[:omitted].nil? || to_map[:omitted] == :omitted)
            elsif value.nil?
              return rule.value_map(:to)[:nil] != :omitted
            elsif ::Lutaml::Model::Utils.empty?(value)
              return rule.value_map(:to)[:empty] != :omitted
            end

            rule.render?(value, instance)
          end
          public :render_value?

          def nil_omitted?(rule)
            rule.value_map(:to)[:nil] == :omitted
          end

          def spell(ns_ctx, name, ns_form)
            ns_ctx ? ns_ctx.spell(name, ns_form) : name
          end

          # Text attach: the address face (leptris#408 adoption)
          # passes raw node addresses — the pointer face mints an
          # FFI::Pointer wrapper per fresh node, the last per-row
          # Ruby-side allocation on the DOM build.
          def append_text(parent, text, doc, cdata: false,
                          escape_entities: false)
            node = text_node(doc, text, cdata,
                             escape_entities: escape_entities)
            status = ::Leptris::XML::FFI.leptris_element_add_child_addr(
              parent.c_address, node.c_address
            )
            unless status.zero?
              raise ::Leptris::XML::Error,
                "text attach failed (status=#{status})"
            end

            node
          end

          # Text-node payload with the interpretive writer's character
          # data contract: escape_entities keeps the text literal (the
          # engine escapes it), the default preprocesses non-standard
          # entity references into markers the final output restores.
          def text_node(doc, text, cdata, escape_entities: false)
            return doc.create_cdata(text) if cdata

            payload = escape_entities ? text : ::Moxml.preprocess_entities(text)
            doc.create_text_node(payload)
          end

          # The interpretive apply_mixed_content over the children emitted
          # so far: the runs interleave with them — the first before the
          # first child, each next one after a child, a trailing run
          # appended (the #1164 tail).
          def interleave_runs(element, runs, doc, cdata: false,
                              escape_entities: false)
            existing = element.children
            # An empty run is still a run: the walk leaves an empty text
            # node for it and spells the element as the open/close pair;
            # dropped here, the element came out self-closing (#1355).
            nodes = runs.map do |run|
              if run.nil?
                nil
              else
                text_node(doc, run.to_s, cdata,
                                                       escape_entities: escape_entities)
              end
            end
            interleaved = [nodes[0]]
            existing.each_with_index do |child, index|
              interleaved << child << nodes[index + 1]
            end
            interleaved.concat(nodes[(existing.size + 1)..] || [])
            element.children = interleaved.compact
          end

          # Whether a Value type hooks the XML format through its own
          # methods (instance to_xml, class from_xml) instead of a
          # registered format serializer. The interpretive writer calls
          # those hooks (serialize_custom_value, from_format); the plan
          # lanes must too — or decline the shape.
          #
          # The verdict is probed through Module#instance_method and
          # Object#method, two allocations per probe, so it is memoized
          # per type. `||=` was the wrong memo: the common answer is
          # FALSE (a plain :string/:integer type hooks nothing), and
          # `false ||= ...` reprobes on every call — two allocations per
          # emitted scalar row, the second-largest site of the round-9
          # emission audit (#1359). Keyed lookup stores false.
          def custom_xml_type?(type)
            return false unless type.is_a?(Class) &&
              type < ::Lutaml::Model::Type::Value

            cache = if Lutaml::Context.main?
                      CUSTOM_XML_TYPE
                    else
                      Lutaml::Context.local(:__lutaml_custom_xml_type__,
                        {}.compare_by_identity)
                    end
            return cache[type] if cache.key?(type)

            cache[type] =
              !type.instance_method(:to_xml).owner.equal?(
                ::Lutaml::Model::Type::Value,
              ) ||
              !type.method(:from_xml).owner.equal?(
                ::Lutaml::Model::Type::Value.singleton_class,
              )
          end
          public :custom_xml_type?

          # The interpretive writer's XML spelling of a scalar (its
          # serialize_value -> serialize_custom_value): a type hooking
          # to_xml is spelled through the wrapped instance; every other
          # type takes the attribute serializer's own path (its String
          # fast path included).
          def scalar_text(value, attr, reg)
            type = attr.type(reg)
            if custom_xml_type?(type)
              return value.to_xml if value.is_a?(type)

              return type.new(value).to_xml
            end

            attr.serialize(value, :xml, reg)
          end

          def value_of(instance, attr, delegate)
            if delegate
              target = instance.public_send(delegate)
              target&.public_send(attr.name)
            else
              instance.public_send(attr.name)
            end
          end

          def row_name(rule, spelling)
            (spelling || rule.name).to_s
          end
        end
      end
    end
  end
end
