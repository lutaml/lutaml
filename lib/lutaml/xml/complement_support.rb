# frozen_string_literal: true

module Lutaml
  module Xml
    # XML side of the first-class Complement (editing rung 1): captures the
    # unmodeled residue of a parsed element into a
    # {Lutaml::Model::Complement} and merges a complement back into the
    # DataModel tree on put.
    #
    # Capture is deliberately conservative about the model's claim:
    # a child whose local name matches any explicit element rule is the
    # mapping's business (including `when_attribute` unmatched
    # occurrences, which drop by contract); every other child, every
    # comment, unmapped processing instruction, non-whitespace text run
    # and the document nodes outside the root become residue.
    module ComplementSupport
      module_function

      CAPTURE_PLAN_SLOT = :__lutaml_complement_capture_plans__
      EMPTY_CAPTURE_PLAN = [nil, [].freeze, [].freeze, {}.freeze].freeze

      # Classification of a mapping's rules that capture_element needs:
      # [content_rule, element_rules, pi_targets, modeled_names]. A pure
      # function of the rules, memoized per mapping identity, register
      # and rule_records_version so residue capture does not rescan (or
      # re-allocate) every rule for every parsed element. Unfinalized
      # mappings still scan live because their rules can still change.
      def capture_plan(mapping, register)
        return EMPTY_CAPTURE_PLAN unless mapping
        return build_capture_plan(mapping, register) unless mapping.finalized?

        cache = if Lutaml::Context.main?
                  @capture_plans ||= {}.compare_by_identity
                else
                  Lutaml::Context.local(CAPTURE_PLAN_SLOT,
                                        {}.compare_by_identity)
                end
        reg_key = register || :default
        version = mapping.rule_records_version
        per_register = cache[mapping] ||= {}
        cached = per_register[reg_key]
        return cached[1] if cached && cached[0] == version

        plan = build_capture_plan(mapping, reg_key)
        per_register[reg_key] = [version, plan].freeze
        plan
      end

      def build_capture_plan(mapping, register)
        rules = mapping.mappings(register)
        content_rule = rules.find(&:content_mapping?)
        element_rules = rules.select do |rule|
          !rule.attribute? && !rule.content_mapping? && !rule.raw_mapping?
        end
        pi_targets = Array(mapping.processing_instruction_mappings).map do |pi|
          pi.target.to_s
        end
        modeled_names = {}
        element_rules.each do |rule|
          rule_local_names(rule).each { |name| modeled_names[name] = true }
        end
        [content_rule, element_rules.freeze, pi_targets.freeze,
         modeled_names.freeze].freeze
      end

      # Build the complement for one parsed element and attach it to
      # +instance+ (the Serialize instance or plain model class).
      def attach(instance, data, mapping, register = nil, options = {})
        element = data.is_a?(::Lutaml::Xml::Document) ? data.root : data
        return unless element.is_a?(XmlElement)

        complement = capture_element(element, mapping, register)
        root = !options.key?(:lutaml_parent)
        if root && element.is_a?(XmlElement)
          capture_document_residue(complement, element.document_residue)
        end
        # Children attach before their parent, so a child that raised the
        # nested-residue flag on this instance's provisional complement
        # describes this instance's own subtree. The instance's own
        # complement carries the flag, or the attach below would drop it
        # and no ancestor would learn about residue below.
        carry_nested_residue!(complement, instance)
        attach_complement(instance, complement)
        parent = options[:lutaml_parent]
        if parent && complement.merge_required?
          ensure_complement(parent).nested_residue!
        end
      end

      # Move the nested-residue flag a child's attach raised on
      # +instance+'s provisional complement onto +complement+. A
      # sibling never reads it: a child's own residue is direct residue,
      # not nested residue, so the flag belongs to the ancestors alone.
      def carry_nested_residue!(complement, instance)
        return if complement.nested_residue?

        provisional = own_complement(instance)
        complement.nested_residue! if provisional&.nested_residue?
      end

      def ensure_complement(instance)
        existing = own_complement(instance)
        return existing if existing

        comp = ::Lutaml::Model::Complement.new(format: :xml)
        attach_complement(instance, comp)
        comp
      end

      def attach_complement(instance, complement)
        return unless instance

        if instance.is_a?(::Lutaml::Model::Complementable)
          instance.complement = complement
        elsif instance.singleton_class.method_defined?(:complement=)
          instance.public_send(:complement=, complement)
        else
          instance.extend(::Lutaml::Model::Complementable)
          instance.complement = complement
        end
      end

      # The complement used for a put: the instance's own complement,
      # merged with an explicit `complement:` option when supplied
      # (put is a merge, never a replacement).
      def complement_for(instance, options = {})
        own = own_complement(instance)
        explicit = options && options[:complement]
        if own && explicit
          own.equal?(explicit) ? own : own.merge(explicit)
        else
          explicit || own
        end
      end

      # The instance's own complement (no explicit merge options).
      def own_complement(instance)
        if instance.is_a?(::Lutaml::Model::Complementable)
          instance.complement
        elsif instance&.singleton_class&.method_defined?(:complement)
          instance.complement
        end
      end

      # Capture one parsed element's direct-child residue.
      def capture_element(element, mapping, register = nil)
        complement = ::Lutaml::Model::Complement.new(format: :xml)
        content_rule, element_rules, pi_targets, modeled_names =
          capture_plan(mapping, register)
        raw_mapping = mapping&.raw_mapping

        collect_namespaces(complement, element)

        # A content-mapped element owns its text runs and flattens any
        # child nodes into them (documented content_child_text_array
        # behavior); a map_all element owns its whole inner content as
        # raw. Neither residue is captured here, or put would emit the
        # modelled content twice. A mixed-content model keeps its residue.
        return complement if (content_rule || raw_mapping) &&
          !mapping&.mixed_content?

        element.children.each do |child|
          next unless child.is_a?(XmlElement)

          entry = capture_child(child, element_rules, content_rule,
                                raw_mapping, pi_targets, modeled_names)
          complement.add_entry(entry) if entry
        end
        complement
      end

      def capture_document_residue(complement, residue)
        return if residue.nil? || residue.empty?

        residue.each do |raw|
          entry = ::Lutaml::Model::Complement::Entry.new(
            kind: raw[:kind],
            name: raw[:name],
            text: raw[:text],
            modeled: false,
            location: raw[:location] || :before_root,
          )
          complement.add_document_residue(entry)
        end
      end

      def capture_child(child, element_rules, content_rule, raw_mapping,
                        pi_targets, modeled_names = nil)
        if child.comment?
          return ::Lutaml::Model::Complement::Entry.new(
            kind: :comment, text: child.text.to_s, modeled: false,
          )
        end
        if child.processing_instruction?
          target = child.unprefixed_name.to_s
          return ::Lutaml::Model::Complement::Entry.new(
            kind: :processing_instruction,
            name: target,
            text: child.text.to_s,
            modeled: pi_targets.include?(target),
          )
        end
        if child.text?
          return capture_text(child, content_rule)
        end
        return unless child.element?

        capture_element_child(child, element_rules, raw_mapping, modeled_names)
      end

      def capture_text(child, content_rule)
        # A content-mapped element owns all of its text runs.
        return nil if content_rule

        text = child.text.to_s
        return nil if text.strip.empty?

        cdata = child.cdata?
        ::Lutaml::Model::Complement::Entry.new(
          kind: cdata ? :cdata : :text,
          name: cdata ? "#cdata-section" : "text",
          text: text,
          raw: cdata ? "<![CDATA[#{text}]]>" : nil,
          modeled: false,
        )
      end

      def capture_element_child(child, element_rules, raw_mapping,
                                modeled_names = nil)
        name = child.unprefixed_name.to_s
        modeled = !!raw_mapping ||
          if modeled_names
            modeled_names.key?(name)
          else
            element_rules.any? { |rule| rule_local_names(rule).include?(name) }
          end
        ::Lutaml::Model::Complement::Entry.new(
          kind: :element,
          name: name,
          namespace_uri: child.namespace_uri,
          namespace_prefix: child.namespace_prefix,
          attributes: element_child_attributes(child),
          raw: modeled ? nil : raw_child_xml(child),
          modeled: modeled,
        )
      end

      def raw_child_xml(child)
        child.to_xml
      rescue StandardError
        nil
      end

      def element_child_attributes(child)
        return nil if child.attributes.nil? || child.attributes.empty?

        child.attributes.each_value.with_object({}) do |attr, result|
          result[attr.name] = attr.value
        end
      end

      def rule_local_names(rule)
        cache = if Lutaml::Context.main?
                  @rule_local_names ||= {}.compare_by_identity
                else
                  Lutaml::Context.local(:__lutaml_complement_rule_local_names__,
                    {}.compare_by_identity)
                end
        cache[rule] ||= begin
          raw = rule.multiple_mappings? ? Array(rule.name) : [rule.name]
          raw.compact.map { |name| name.to_s.split(":").last }.uniq
        end
      end

      def collect_namespaces(complement, element)
        element.own_namespaces.each do |prefix, namespace|
          uri = namespace.is_a?(String) ? namespace : namespace.uri
          complement.add_namespace_use(uri, prefix: prefix,
                                            declared_at: :root)
        end
        add_element_namespace(complement, element)
        element.children.each do |child|
          next unless child.is_a?(XmlElement) && child.element?

          add_element_namespace(complement, child)
          child.attributes.each_value do |attr|
            add_attribute_namespace(complement, attr)
          end
        end
      end

      def add_element_namespace(complement, element)
        uri = element.namespace_uri
        return if uri.nil? || uri.empty?

        complement.add_namespace_use(uri, prefix: element.namespace_prefix,
                                          declared_at: :element)
      end

      def add_attribute_namespace(complement, attr)
        uri = attr.namespace
        return if uri.nil? || uri.empty?

        complement.add_namespace_use(uri, prefix: attr.namespace_prefix,
                                          declared_at: :attribute)
      end

      # Merge the complement into a transformed DataModel root.
      #
      # ordered_walk: the ordered applier already emitted the document
      # order (including comments/text and our unknown/PI hook), so the
      # child residue merge is skipped; document-level residue and
      # namespace additions still apply.
      def merge(root, instance, _mapping = nil, options = {},
                ordered_walk: false)
        complement = complement_for(instance, options)
        return root if complement.nil?

        merge_document_residue(root, complement)
        merge_namespace_additions(root, complement)
        merge_child_residue(root, complement) unless ordered_walk
        root
      end

      def merge_document_residue(root, complement)
        complement.document_residue.each do |entry|
          node = document_residue_node(entry)
          next if node.nil?

          if entry.location == :after_root
            root.document_children_after << node
          else
            root.document_children_before << node
          end
        end
      end

      def document_residue_node(entry)
        case entry.kind
        when :comment
          ::Lutaml::Xml::DataModel::XmlComment.new(entry.text.to_s)
        when :processing_instruction
          ::Lutaml::Xml::DataModel::XmlProcessingInstruction.new(
            entry.name.to_s, entry.text.to_s
          )
        when :text, :cdata
          entry.raw || entry.text.to_s
        end
      end

      def merge_namespace_additions(root, complement)
        additions = complement.namespace_additions
        return if additions.empty?

        ns_map = root.complement_namespaces ||= {}
        additions.each do |use|
          ns_map[use.prefix] = use.uri
        end
      end

      def merge_child_residue(root, complement)
        residues = complement.residue_entries
        return if residues.empty?

        entries = complement.entries
        generated = root.children
        anchors = match_anchors(entries, generated)
        buckets = build_buckets(entries, anchors)

        result = []
        buckets[:start].each do |entry|
          node = residue_node(entry)
          result << node if node
        end
        generated.each do |node|
          (buckets[:before][node] || []).each do |entry|
            child = residue_node(entry)
            result << child if child
          end
          result << node
          (buckets[:after][node] || []).each do |entry|
            child = residue_node(entry)
            result << child if child
          end
        end
        buckets[:end].each do |entry|
          node = residue_node(entry)
          result << node if node
        end
        generated.replace(result)
      end

      def match_anchors(entries, generated)
        anchors = {}.compare_by_identity
        used = {}.compare_by_identity
        entries.each do |entry|
          next unless entry.modeled && entry.element?

          node = generated.find do |child|
            !used[child] && node_matches_entry?(child, entry)
          end
          next unless node

          anchors[entry] = node
          used[node] = true
        end
        anchors
      end

      def node_matches_entry?(node, entry)
        return false unless node.is_a?(::Lutaml::Xml::DataModel::XmlElement)

        node.name.to_s == entry.name.to_s
      end

      def build_buckets(entries, anchors)
        buckets = { start: [], end: [], before: {}.compare_by_identity,
                    after: {}.compare_by_identity }
        entries.each_with_index do |entry, index|
          next unless entry.residue?

          prev_anchor = nil
          index.downto(0) do |i|
            candidate = entries[i]
            if anchors.key?(candidate)
              prev_anchor = anchors[candidate]
              break
            end
          end
          next_anchor = nil
          ((index + 1)...entries.length).each do |i|
            candidate = entries[i]
            if anchors.key?(candidate)
              next_anchor = anchors[candidate]
              break
            end
          end
          if next_anchor
            (buckets[:before][next_anchor] ||= []) << entry
          elsif prev_anchor
            (buckets[:after][prev_anchor] ||= []) << entry
          elsif anchors.empty? || prev_anchor.nil?
            buckets[:start] << entry
          else
            buckets[:end] << entry
          end
        end
        buckets
      end

      def residue_node(entry)
        case entry.kind
        when :comment
          ::Lutaml::Xml::DataModel::XmlComment.new(entry.text.to_s)
        when :processing_instruction
          ::Lutaml::Xml::DataModel::XmlProcessingInstruction.new(
            entry.name.to_s, entry.text.to_s
          )
        when :text, :cdata
          entry.raw || entry.text.to_s
        when :element
          raw = entry.raw || fallback_element_xml(entry)
          ::Lutaml::Xml::DataModel::XmlRawFragment.new(raw) if raw
        end
      end

      def fallback_element_xml(entry)
        "<#{entry.qualified_name}/>"
      end
    end
  end
end
