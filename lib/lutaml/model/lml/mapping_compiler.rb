# frozen_string_literal: true

require "lutaml/model"
require_relative "rejected_error"
require_relative "ordered_content"

module Lutaml
  module Model
    module Lml
      # Rebuilds the XML / JSON / YAML mapping policies of a materialized
      # Ruby declaration graph from a validated neutral LML bundle
      # (lutaml#1033, card 03b).
      #
      #   classes = Materialization.build(bundle, ...)   # attributes (03a)
      #   MappingCompiler.apply(classes, bundle)         # mappings (here)
      #
      # Two phases keep a refusal from leaving half-declared classes:
      # `plan` translates every model's mapping documents into DSL calls
      # (raising a named RejectedError for anything with no declarative
      # Ruby form) and only then `declare` runs the DSL. Nothing is
      # evaluated from the document: rule keys are matched against a
      # closed list, policy names against closed tables, and namespaces
      # become fresh Lutaml::Xml::Namespace classes built from the
      # document's uri/prefix strings.
      #
      # Order data is not stored in the mapping: a model that declares an
      # +ordered_content+ descriptor gets an +ordered+ XML mapping (unless
      # the document already says mixed), after which OrderedContent
      # captures and applies the per-instance tokens.
      class MappingCompiler
        XML_FORMAT_KEYS = %w[root namespace rules ordered mixed_content
                             sequence].freeze
        KEY_VALUE_FORMAT_KEYS = %w[namespace rules].freeze
        RDF_MAPPING_KEYS = %w[version namespaces subject types predicates
                              members context].freeze
        XML_RULE_KEYS = %w[kind name to namespace cdata render
                           discriminator when_attribute unmatched].freeze
        KEY_VALUE_RULE_KEYS = %w[key to custom render child_mappings root_mappings
                                 discriminator when_attribute unmatched].freeze
        KEYED_RULE_KEYS = %w[child_mappings root_mappings].freeze
        XML_KINDS = %w[attribute element content any_attribute].freeze
        RENDER_KEYS = %w[nil empty default].freeze
        # Render policy name -> map_* option, per slot. The slot's
        # "natural" policy is the plain `true`; Ruby reads the rest as
        # symbols (see MappingRule#render_as).
        RENDER_NIL = { "omit" => false, "as_nil" => true,
                       "as_empty" => :as_empty, "as_blank" => :as_blank }.freeze
        RENDER_EMPTY = { "omit" => false, "as_empty" => true,
                         "as_nil" => :as_nil, "as_blank" => :as_blank }.freeze
        FORMATS = %w[xml json yaml toml rdf].freeze

        Plan = Struct.new(:id, :klass, :format, :steps)

        # @param model_map [Hash{String=>Class}] model id => class, as
        #   returned by Materialization.build
        # @param bundle [Hash, #to_h] a validated bundle (string keys)
        # @return [Hash{String=>Class}] model_map, with mappings declared
        def self.apply(model_map, bundle)
          new(model_map, bundle).apply
        end

        def initialize(model_map, bundle)
          @model_map = model_map
          @bundle = bundle.respond_to?(:to_h) ? bundle.to_h : bundle
          @namespaces = {}
          @rdf_namespaces = {}
          @rdf_uri_namespaces = {}
          @hooks = ::Hash.new { |table, id| table[id] = {} }
        end

        def apply
          plans = models.flat_map { |id, document| plan_model(id, document) }
          plans.each { |plan| declare(plan) }
          install_hooks
          @model_map
        end

        private

        def models
          (@bundle["models"] || {}).sort_by { |id, _| id }
        end

        def fail!(reason, detail, id, **context)
          raise RejectedError.new(reason, nil, detail, model_id: id, **context)
        end

        # -- planning ---------------------------------------------------

        def plan_model(id, document)
          klass = @model_map.fetch(id) do
            fail!(:dangling_reference, "no class for model #{id} in the model map", id)
          end
          reject_reserved!(id, document)
          check_ordered_descriptor(id, document)
          (document["mappings"] || {}).sort_by { |format, _| format }.map do |format, mapping|
            plan_format(id, document, klass, format, mapping)
          end
        end

        def reject_reserved!(id, document)
          reserved = document["attributes"].to_a.any? { |a| a["name"] == OrderedContent::MEMBER }
          return unless reserved

          fail!(:reserved_member, "#{OrderedContent::MEMBER} is reserved for ordered content", id)
        end

        def check_ordered_descriptor(id, document)
          return unless document.key?("ordered_content")

          descriptor = document["ordered_content"]
          return if descriptor.is_a?(::Hash) && descriptor["member"] == OrderedContent::MEMBER &&
            descriptor["version"] == OrderedContent::VERSION

          fail!(:invalid_ordered_content,
                "expected {member: #{OrderedContent::MEMBER}, version: #{OrderedContent::VERSION}}", id)
        end

        def plan_format(id, document, klass, format, mapping)
          unless FORMATS.include?(format)
            fail!(:unsupported_format, "format #{format}", id, format: format)
          end
          if klass.mappings.key?(format.to_sym)
            fail!(:unsupported_mapping, "#{format} mapping already declared on the class", id,
                  format: format)
          end

          steps = if format == "xml"
                    xml_steps(id, document, mapping)
                  elsif format == "rdf"
                    rdf_steps(id, document, mapping)
                  else
                    key_value_steps(id, document, mapping, format)
                  end
          Plan.new(id, klass, format, steps)
        end

        def only_keys!(id, node, allowed, format, where)
          extra = node.keys - allowed
          return if extra.empty?

          fail!(:unsupported_mapping, "#{where}: no declarative form for #{extra.sort.join(', ')}", id,
                format: format)
        end

        def attribute_names(document)
          document["attributes"].to_a.map { |a| a["name"] }
        end

        # -- XML ----------------------------------------------------------

        def xml_steps(id, document, mapping)
          only_keys!(id, mapping, XML_FORMAT_KEYS, "xml", "mapping")
          reject_sequence!(id, mapping)
          steps = []
          root = mapping["root"]
          unless root.nil? || (root.is_a?(::Hash) && (root["element"].nil? || root["element"].is_a?(::String)))
            fail!(:invalid_document, "xml root must be an object with a string element", id, format: "xml")
          end
          steps << [:element, [root["element"]], {}] if root && root["element"]
          steps.concat(order_steps(document, mapping))
          steps.concat(namespace_steps(id, mapping["namespace"], "xml"))
          known = attribute_names(document)
          namespaced = mapping.dig("namespace", "mode") == "uri"
          mapping.fetch("rules", []).each_with_index do |rule, index|
            steps << xml_rule_step(id, rule, index, known, namespaced: namespaced, parent_namespace: mapping["namespace"])
          end
          steps
        end

        def reject_sequence!(id, mapping)
          return if mapping["sequence"].nil? || mapping["sequence"].empty?

          fail!(:unsupported_mapping, "sequence/choice compositors have no Ruby reconstruction yet", id,
                format: "xml")
        end

        # mixed (root.mixed or mixed_content) implies ordered; a model
        # that declares per-instance order data needs an ordered mapping.
        def order_steps(document, mapping)
          mixed = mapping["mixed_content"] || mapping["root"]&.fetch("mixed", nil)
          return [[:mixed_content, [], {}]] if mixed
          return [[:ordered, [], {}]] if mapping["ordered"] || document.key?("ordered_content")

          []
        end

        def xml_rule_step(id, rule, index, known, namespaced: false, parent_namespace: nil)
          where = "rules/#{index}"
          only_keys!(id, rule, XML_RULE_KEYS, "xml", where)
          kind = rule["kind"]
          unless XML_KINDS.include?(kind)
            fail!(:unsupported_mapping, "#{where}: rule kind #{RejectedError.show(kind)}", id, format: "xml")
          end
          return any_attribute_step(id, rule, known, where) if kind == "any_attribute"

          to = target(id, rule, known, where, "xml", required: kind != "content")
          options = { to: to }.compact
          options.merge!(render_options(id, rule["render"], where, "xml"))
          return content_step(id, rule, options, where) if kind == "content"

          rule_step(id, rule, kind, options, where, namespaced: namespaced, parent_namespace: parent_namespace)
        end

        def any_attribute_step(id, rule, known, where)
          only_keys!(id, rule, %w[kind to], "xml", where)
          [:map_all_attributes, [], { to: target(id, rule, known, where, "xml") }]
        end

        def content_step(id, rule, options, where)
          reject_content_extras!(id, rule, where)
          options[:cdata] = true if rule["cdata"]
          [:map_content, [], options]
        end

        def reject_content_extras!(id, rule, where)
          extras = %w[name discriminator namespace when_attribute unmatched].select { |key| rule.key?(key) }
          return if extras.empty?

          fail!(:unsupported_mapping, "#{where}: content rule cannot carry #{extras.join(', ')}", id,
                format: "xml")
        end

        # lutaml#88: a rule's expanded `when_attribute` pairs and `unmatched`
        # policy become the Ruby DSL options of the same name.
        def when_attribute_options(id, rule, where, format)
          options = {}
          pairs = rule["when_attribute"]
          if rule.key?("when_attribute")
            unless pairs.is_a?(::Hash) && !pairs.empty? &&
                pairs.all? { |name, value| name.is_a?(::String) && !name.empty? && value.is_a?(::String) }
              fail!(:unsupported_mapping,
                    "#{where}: when_attribute must map non-empty attribute names to string values", id,
                    format: format)
            end
            options[:when_attribute] = pairs
          end
          if rule.key?("unmatched")
            policy = rule["unmatched"]
            unless %w[drop raise].include?(policy)
              fail!(:unsupported_mapping, "#{where}: unmatched must be drop or raise", id, format: format)
            end
            if policy == "raise" && !(pairs.is_a?(::Hash) && !pairs.empty?)
              fail!(:unsupported_mapping, "#{where}: unmatched: raise requires when_attribute", id,
                    format: format)
            end
            options[:unmatched] = policy.to_sym
          end
          options
        end

        def rule_step(id, rule, kind, options, where, namespaced: false, parent_namespace: nil)
          names = names_of(id, rule["name"], where, "xml")
          if kind == "attribute"
            fail!(:unsupported_mapping, "#{where}: cdata on an attribute", id, format: "xml") if rule["cdata"]
            fail!(:unsupported_mapping, "#{where}: discriminator on an attribute", id, format: "xml") if rule["discriminator"]
            if rule.key?("when_attribute") || rule.key?("unmatched")
              fail!(:unsupported_mapping, "#{where}: when_attribute applies only to XML element rules",
                    id, format: "xml")
            end
          else
            options[:cdata] = true if rule["cdata"]
            poly = polymorphic(id, rule["discriminator"], where, "xml")
            options[:polymorphic] = poly if poly
            options.merge!(when_attribute_options(id, rule, where, "xml"))
          end
          namespace_option(id, rule["namespace"], where, options,
                           attribute: kind == "attribute", parent_namespace: parent_namespace)
          qualify_inherited_element!(id, rule, kind, options, namespaced)
          [kind == "attribute" ? :map_attribute : :map_element, [names], options]
        end

        # A rule namespace is either the model's own (inherit — what the
        # DSL does when nothing is said), an explicit opt-out, or the
        # namespace the attribute's TYPE already declares (the only way
        # Ruby's DSL expresses a rule-level uri, e.g. xml:id through the
        # trusted XmlIdType binding), or an attribute written in the model's own
        # declared namespace (explicit qualified form). Anything else is a named
        # rejection rather than a silent drop.
        def namespace_option(id, node, where, options, attribute: false, parent_namespace: nil)
          return if node.nil?

          case node["mode"]
          when "inherit" then nil
          when "unqualified" then options[:namespace] = nil
          when "uri" then uri_namespace!(id, node, where, options, attribute, parent_namespace)
          else
            fail!(:unsupported_mapping,
                  "#{where}: rule-level namespace #{node['mode']} is not expressible in the Ruby mapping DSL",
                  id, format: "xml")
          end
        end

        def uri_namespace!(id, node, where, options, attribute, parent_namespace)
          if attribute && parent_namespace&.fetch("mode", nil) == "uri" && node["uri"] == parent_namespace["uri"]
            options[:form] = :qualified
          else
            type_namespace!(id, node, where, options[:to])
          end
        end

        # An element of a namespaced model that is stated as `inherit` is in
        # the model's namespace. The DSL says so with form: :qualified for a
        # scalar member (a model-typed member takes its namespace from its own
        # type); without it the scalar would follow the schema's default form.
        def qualify_inherited_element!(id, rule, kind, options, namespaced)
          return unless namespaced && kind == "element" && rule.dig("namespace", "mode") == "inherit"

          attribute = @model_map.fetch(id).attributes[options[:to]]
          type = attribute&.type(nil)
          return if type.is_a?(::Class) && type.include?(Lutaml::Model::Serialize)

          options[:form] = :qualified
        end

        # The rule's uri (and prefix, when stated) must be exactly what the
        # bound attribute type declares; the DSL then produces it by itself.
        def type_namespace!(id, node, where, target)
          attribute = @model_map.fetch(id).attributes[target]
          declared = attribute&.type_namespace_class(nil)
          if declared.nil? || declared == :blank || declared.uri != node["uri"] ||
              (node["prefix"] && node["prefix"] != declared.prefix_default.to_s)
            fail!(:unsupported_mapping,
                  "#{where}: rule-level namespace #{RejectedError.show(node['uri'])} is not declared by the " \
                  "type of #{target.inspect}; the Ruby mapping DSL can only take it from the bound type",
                  id, format: "xml")
          end
        end

        def names_of(id, names, where, format)
          unless names.is_a?(::Array) && !names.empty? && names.all?(::String)
            fail!(:invalid_document, "#{where}: name/key must be a non-empty string array", id, format: format)
          end
          names.length == 1 ? names.first : names
        end

        def target(id, rule, known, where, format, required: true)
          to = rule["to"]
          if to.nil?
            return nil unless required

            fail!(:unsupported_mapping, "#{where}: rule has no `to` (custom with: methods are executable)", id,
                  format: format)
          end
          unless known.include?(to)
            fail!(:dangling_reference, "#{where}: `to` #{RejectedError.show(to)} is not an attribute of the model", id,
                  format: format)
          end
          to.to_sym
        end

        # -- RDF / linked-data --------------------------------------------

        def ensure_rdf_formats!
          [Lutaml::JsonLd, Lutaml::YamlLd, Lutaml::Turtle]
        end

        def rdf_namespace_class(uri, prefix)
          @rdf_namespaces[[uri, prefix]] ||= Class.new(Lutaml::Rdf::Namespace) do
            uri(uri)
            prefix(prefix)
          end
        end

        # A predicate/member namespace stated only by URI is not part of the
        # mapping's declared namespace set; no prefix is assigned so a
        # re-export keeps the `namespace_uri` spelling.
        def rdf_uri_namespace_class(uri)
          @rdf_uri_namespaces[uri] ||= Class.new(Lutaml::Rdf::Namespace) do
            uri(uri)
          end
        end

        def rdf_namespace_reference(id, node, prefixes, where)
          if node.key?("namespace")
            prefix = node["namespace"]
            return prefixes.fetch(prefix) do
              fail!(:dangling_reference, "#{where}: namespace prefix #{RejectedError.show(prefix)} is not declared",
                    id, format: "rdf")
            end
          end
          if node.key?("namespace_uri")
            uri = node["namespace_uri"]
            unless uri.is_a?(::String) && !uri.empty?
              fail!(:invalid_document, "#{where}: namespace_uri must be a non-empty string", id, format: "rdf")
            end
            return rdf_uri_namespace_class(uri)
          end
          fail!(:invalid_document, "#{where}: namespace is required", id, format: "rdf")
        end

        def rdf_steps(id, document, mapping)
          only_keys!(id, mapping, RDF_MAPPING_KEYS, "rdf", "mapping")
          ensure_rdf_formats!
          if mapping.key?("context")
            fail!(:unsupported_mapping,
                  "mapping: explicit RDF context transforms have no Ruby mapping DSL reconstruction",
                  id, format: "rdf")
          end
          known = attribute_names(document)
          prefixes = {}
          namespace_classes = []
          mapping.fetch("namespaces", []).each_with_index do |entry, index|
            where = "namespaces/#{index}"
            only_keys!(id, entry, %w[prefix uri], "rdf", where)
            prefix = entry["prefix"]
            uri = entry["uri"]
            unless prefix.is_a?(::String) && !prefix.empty? &&
                uri.is_a?(::String) && !uri.empty?
              fail!(:invalid_document, "#{where}: namespace requires prefix and uri strings",
                    id, format: "rdf")
            end
            next if prefixes.key?(prefix)

            namespace_class = rdf_namespace_class(uri, prefix)
            prefixes[prefix] = namespace_class
            namespace_classes << namespace_class
          end
          steps = []
          steps << [:namespace, namespace_classes, {}] unless namespace_classes.empty?
          types = mapping["types"]
          if types.is_a?(::Array) && !types.empty?
            unless types.all? { |value| value.is_a?(::String) && !value.empty? }
              fail!(:invalid_document, "types: RDF types must be non-empty strings", id, format: "rdf")
            end
            steps << [:types, types, {}]
          end
          steps << rdf_subject_step(id, mapping["subject"]) if mapping.key?("subject")
          mapping.fetch("predicates", []).each_with_index do |rule, index|
            steps << rdf_predicate_step(id, rule, index, known, prefixes)
          end
          mapping.fetch("members", []).each_with_index do |rule, index|
            steps << rdf_member_step(id, rule, index, known, prefixes)
          end
          steps
        end

        def rdf_subject_step(id, node)
          only_keys!(id, node, %w[template host], "rdf", "subject")
          if node.key?("host")
            fail!(:unsupported_mapping,
                  "subject: host binding #{RejectedError.show(node['host'])} has no Ruby reconstruction " \
                  "without a trusted binding", id, format: "rdf")
          end
          template = node["template"]
          unless template.is_a?(::String) && !template.empty?
            fail!(:invalid_document, "subject requires a template string", id, format: "rdf")
          end
          [:subject, [template], {}]
        end

        def rdf_predicate_step(id, rule, index, known, prefixes)
          where = "predicates/#{index}"
          only_keys!(id, rule, %w[predicate namespace namespace_uri to kind
                                  lang_tagged uri_reference], "rdf", where)
          name = rule["predicate"]
          to = rule["to"]
          unless name.is_a?(::String) && !name.empty? &&
              to.is_a?(::String) && !to.empty?
            fail!(:invalid_document, "#{where}: predicate requires predicate and to", id, format: "rdf")
          end
          unless known.include?(to)
            fail!(:dangling_reference, "#{where}: `to` #{RejectedError.show(to)} is not an attribute of the model",
                  id, format: "rdf")
          end
          namespace = rdf_namespace_reference(id, rule, prefixes, where)
          kind = rule["kind"]
          lang_tagged = kind == "lang_tagged" || rule["lang_tagged"] == true
          uri_reference = kind == "uri_reference" || rule["uri_reference"] == true
          [:predicate, [name.to_sym],
           { namespace: namespace, to: to.to_sym,
             lang_tagged: lang_tagged, uri_reference: uri_reference }]
        end

        def rdf_member_step(id, rule, index, known, prefixes)
          where = "members/#{index}"
          only_keys!(id, rule, %w[attr link], "rdf", where)
          attr_name = rule["attr"]
          unless attr_name.is_a?(::String) && !attr_name.empty? && known.include?(attr_name)
            fail!(:dangling_reference,
                  "#{where}: member #{RejectedError.show(attr_name)} is not an attribute of the model",
                  id, format: "rdf")
          end
          options = {}
          if rule.key?("link")
            link = rule["link"]
            case link
            when ::String
              fail!(:invalid_document, "#{where}: member link must not be empty", id, format: "rdf") if link.empty?
              options[:link] = link
            when ::Hash
              only_keys!(id, link, %w[predicate namespace namespace_uri host], "rdf", "#{where}/link")
              if link.key?("host")
                fail!(:unsupported_mapping,
                      "#{where}: host binding #{RejectedError.show(link['host'])} has no Ruby " \
                      "reconstruction without a trusted binding", id, format: "rdf")
              end
              predicate = link["predicate"]
              unless predicate.is_a?(::String) && !predicate.empty?
                fail!(:invalid_document, "#{where}: member link requires predicate", id, format: "rdf")
              end
              options[:predicate_name] = predicate.to_sym
              options[:namespace] = rdf_namespace_reference(id, link, prefixes, "#{where}/link")
            else
              fail!(:invalid_document, "#{where}: member link must be a string or object", id, format: "rdf")
            end
          end
          [:members, [attr_name.to_sym], options]
        end

        # -- key-value ----------------------------------------------------

        def key_value_steps(id, document, mapping, format)
          only_keys!(id, mapping, KEY_VALUE_FORMAT_KEYS, format, "mapping")
          namespace_steps(id, mapping["namespace"], format)
          known = attribute_names(document)
          rules = mapping.fetch("rules", [])
          reject_keyed_partition_mix!(id, rules, format)
          rules.each_with_index.map do |rule, index|
            key_value_rule_step(id, rule, index, known, format)
          end
        end

        def reject_keyed_partition_mix!(id, rules, format)
          groups = {}
          rules.each do |rule|
            next unless rule.is_a?(::Hash)

            key = rule["key"].is_a?(::Array) ? rule["key"].first : nil
            key = rule["to"] if key.nil?
            key = key.to_s
            entry = (groups[key] ||= { keyed: false, item: false, partitioned: false })
            if KEYED_RULE_KEYS.any? { |k| rule[k].is_a?(::Hash) && !rule[k].empty? }
              entry[:keyed] = true
            else
              entry[:item] = true
            end
            entry[:partitioned] = true if rule["when_attribute"].is_a?(::Hash) &&
              !rule["when_attribute"].empty?
          end
          groups.each do |key, entry|
            next unless entry[:partitioned] && entry[:keyed] && entry[:item]

            fail!(:unsupported_mapping,
                  "when_attribute cannot mix keyed/child-mapping rules with item rules on wire key #{key}",
                  id, format: format)
          end
        end

        def key_value_rule_step(id, rule, index, known, format)
          where = "rules/#{index}"
          only_keys!(id, rule, KEY_VALUE_RULE_KEYS, format, where)
          hooks = custom_hooks(id, rule["custom"], where, format)
          options = { to: target(id, rule, known, where, format, required: hooks.nil?) }.compact
          options[:with] = hooks if hooks
          options.merge!(render_options(id, rule["render"], where, format))
          poly = polymorphic(id, rule["discriminator"], where, format)
          options[:polymorphic] = poly if poly
          when_options = when_attribute_options(id, rule, where, format)
          if hooks && when_options[:when_attribute]
            fail!(:unsupported_mapping, "#{where}: when_attribute cannot be combined with custom hooks",
                  id, format: format)
          end
          options.merge!(when_options)
          options[:child_mappings] = symbolize(rule["child_mappings"]) if rule["child_mappings"]
          options[:root_mappings] = symbolize(rule["root_mappings"]) if rule["root_mappings"]
          [:map, [names_of(id, rule["key"], where, format)], options]
        end

        # `custom` names hand-written hooks. They become failing stub methods
        # (see HandwrittenSerialization); a name serves one direction only.
        def custom_hooks(id, node, where, format)
          return nil if node.nil?

          hooks = node.slice("to", "from").transform_keys(&:to_sym).transform_values(&:to_sym)
          hooks.dup.each do |direction, name|
            known = @hooks[id][name.to_s]
            if known && known != direction
              fail!(:unsupported_mapping, "#{where}: hook #{name} is used as both a to and a from hook", id,
                    format: format)
            end
            @hooks[id][name.to_s] = direction
          end
          complete_directions(id, hooks)
        end

        # Ruby's `with:` takes both directions; the absent one is an internal
        # stub that fails by name when that direction is attempted.
        def complete_directions(id, hooks)
          { to: :from, from: :to }.each do |present, missing|
            next unless hooks.key?(present) && !hooks.key?(missing)

            stub = HandwrittenSerialization.absent_name(missing, hooks[present])
            @hooks[id][stub] = missing
            hooks = hooks.merge(missing => stub.to_sym)
          end
          hooks.slice(:to, :from)
        end

        def install_hooks
          @hooks.each do |id, table|
            klass = @model_map.fetch(id)
            klass.extend(HandwrittenSerialization)
            klass.lml_declare_serialization_hooks(table)
          end
        end

        def symbolize(node)
          case node
          when ::Hash then node.to_h { |key, value| [key.to_sym, symbolize(value)] }
          when ::Array then node.map { |item| symbolize(item) }
          when ::String then node.to_sym
          else node
          end
        end

        # -- shared pieces ------------------------------------------------

        def namespace_steps(id, node, format)
          return [] if node.nil? || node["mode"] == "inherit"
          return [[:namespace, [:blank], {}]] if node["mode"] == "unqualified" && format == "xml"

          if node["mode"] == "uri" && format == "xml"
            return [[:namespace, [namespace_class(node["uri"], node["prefix"])], {}]]
          end

          fail!(:unsupported_mapping, "namespace #{node['mode']} on a #{format} mapping", id, format: format)
        end

        def namespace_class(uri, prefix)
          unless prefix.nil? || prefix.is_a?(::String)
            fail!(:invalid_document, "namespace prefix must be a string", nil, format: "xml")
          end
          @namespaces[[uri, prefix]] ||= Class.new(Lutaml::Xml::Namespace) do
            uri(uri)
            prefix_default(prefix) if prefix
          end
        end

        # render {nil, empty, default}: absent slots keep the documented
        # Ruby default (never guessed truthiness).
        def render_options(id, render, where, format)
          return {} if render.nil?

          extra = render.keys - RENDER_KEYS
          unless extra.empty?
            fail!(:unsupported_mapping, "#{where}: render #{extra.sort.join(', ')}", id, format: format)
          end
          options = {}
          options[:render_nil] = render_policy(id, RENDER_NIL, render["nil"], where, format) if render.key?("nil")
          options[:render_empty] = render_policy(id, RENDER_EMPTY, render["empty"], where, format) if render.key?("empty")
          if render.key?("default")
            unless [true, false].include?(render["default"])
              fail!(:unsupported_mapping, "#{where}: render default must be boolean", id, format: format)
            end
            options[:render_default] = render["default"]
          end
          options
        end

        def render_policy(id, table, name, where, format)
          return table.fetch(name) if table.key?(name)

          fail!(:unsupported_mapping, "#{where}: render policy #{RejectedError.show(name)}", id, format: format)
        end

        # Ruby resolves class_map values with Object.const_get(string),
        # so a polymorphic target must be an installed, reachable
        # constant; an anonymous or detached class has no such name.
        def polymorphic(id, discriminator, where, format)
          return nil if discriminator.nil?

          cases = discriminator["cases"].to_h do |wire, target_id|
            [wire, constant_name(id, target_id, where, format)]
          end
          # String key: Ruby looks the wire value up with `value[attribute]`
          # on parsed (string-keyed) data, so a symbol never matches.
          { attribute: discriminator["attribute"], class_map: cases }
        end

        def constant_name(id, target_id, where, format)
          klass = @model_map[target_id]
          if klass.nil?
            fail!(:unknown_discriminator, "#{where}: case target #{target_id} is not in the model map", id,
                  format: format)
          end
          name = klass.name
          return name if installed_constant?(name, klass)

          fail!(:unsupported_mapping,
                "#{where}: polymorphic target #{target_id} needs an installed constant " \
                "(Ruby resolves class_map by Object.const_get)", id, format: format)
        end

        def installed_constant?(name, klass)
          !name.nil? && Object.const_get(name).equal?(klass)
        rescue NameError
          false
        end

        # -- declaration --------------------------------------------------

        def declare(plan)
          steps = plan.steps
          plan.klass.public_send(plan.format) do
            steps.each { |name, args, options| public_send(name, *args, **options) }
          end
        rescue Lutaml::Model::IncorrectMappingArgumentsError, Lutaml::Xml::Error::InvalidNamespaceError => e
          raise RejectedError.new(:unsupported_mapping, nil, e.message, model_id: plan.id, format: plan.format)
        end
      end
    end
  end
end
