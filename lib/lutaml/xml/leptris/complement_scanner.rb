# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # Editing rung 1 on the compiled (leptris) lane: inspect the parsed
      # engine document against the compiled plan before hydrating.
      #
      # Root-level residue (unknown children, comments, processing
      # instructions, unmodeled text runs, document-level nodes) is
      # threaded: the scanner captures it into the complement attached
      # to the hydrated root, and a later put that must merge the
      # complement records the capability clause(s) and uses the
      # interpretive serializer.
      #
      # Residue of a node with a model instance of its own is threaded
      # the same way: the scanner walks the node's subtree against its
      # tree and builds the complement the interpretive lane would have
      # captured for it — the entries (unmodeled elements, comments,
      # processing instructions, unmodeled text runs), the namespaces
      # and the nested-residue flags. The hydrator attaches each to the
      # instance it builds from that node; an entry no instance claims
      # hands the document to the interpretive lane.
      #
      # Residue the scanner cannot thread (an unknown element or comment
      # below an element with no model of its own), or a prefix spelling
      # the plan emission would canonicalize, records the exact clause
      # and the interpretive lane parses the document instead
      # (PLAN_COMPILE_STATS names the clause).
      #
      # A clean document gets a metadata complement (namespaces seen,
      # prefix spellings, direct-child order entries) attached to the
      # hydrated root, so `from_xml` always yields model + complement.
      module ComplementScanner
        Report = ::Struct.new(:clauses, :complement, :child_complements,
                              keyword_init: true) do
          def residue?
            !clauses.empty?
          end
        end

        class << self
          def scan(document, plan)
            scanner = Scanner.new(plan)
            scanner.scan_document(document)
            Report.new(clauses: scanner.clauses,
                       complement: scanner.complement,
                       child_complements: scanner.child_complements)
          end

          def record_clauses(clauses)
            clauses.each { |clause| PlanCompiler.opt_out!(clause) }
          end

          def record_complement(complement)
            clauses_for(complement).each do |clause|
              PlanCompiler.opt_out!(clause)
            end
          end

          def clauses_for(complement)
            clauses = []
            unless complement.unknown_child_entries.empty?
              clauses << :complement_unknown_children
            end
            unless complement.comments.empty?
              clauses << :complement_comments
            end
            unless complement.processing_instructions.empty?
              clauses << :complement_processing_instructions
            end
            unless complement.text_residue.empty?
              clauses << :complement_text_residue
            end
            unless complement.document_residue.empty?
              clauses << :complement_document_residue
            end
            unless complement.namespace_additions.empty?
              clauses << :complement_namespace_additions
            end
            clauses << :complement_nested_residue if complement.nested_residue?
            clauses
          end

          # Attach the metadata/residue complement to a hydrated root.
          def attach_clean(instance, complement)
            return unless instance.is_a?(::Lutaml::Model::Complementable)

            instance.complement = complement
          end
        end

        # One scan pass: collects fallback clauses (unthreadable nested
        # residue / prefix mismatch), builds the complement attached to
        # the hydrated root, and the complements of the natively
        # hydrated children that carry residue.
        class Scanner
          # ASCII whitespace and NUL — the same characters String#strip
          # removes; match? avoids allocating a stripped copy per text
          # run (object profile: String#strip 4.5% of from_xml allocs).
          BLANK_TEXT = /\A[ \t\r\n\f\v\0]*\z/

          attr_reader :clauses, :complement, :child_complements

          def initialize(plan)
            @plan = plan
            @tree = plan[:tree]
            @expected_prefixes = expected_prefixes(@tree)
            @clauses = []
            @seen_clauses = {}
            @complement = ::Lutaml::Model::Complement.new(format: :xml)
            @child_complements = {}.compare_by_identity
          end

          def scan_document(document)
            seen_root = false
            document.children.each do |child|
              if !seen_root && child.is_a?(::Leptris::XML::Element)
                seen_root = true
                seed_namespaces(child)
                scan_element(child, @tree, root: true)
              else
                scan_document_node(child,
                                   seen_root ? :after_root : :before_root)
              end
            end
          end

          private

          # Seed the root complement's namespace metadata from the
          # engine's subtree declaration snapshot in one crossing
          # instead of resolving namespace/declarations per element
          # (object profile: 30,003 allocations across 5 parses of the
          # 500-row document, 15.7%). The snapshot yields every
          # (element, declaration) row in document order with its path
          # relative to the root ([] = root); a namespace declaration
          # row carries every (uri, prefix) pair element resolution
          # could produce, and add_namespace_use keeps the first
          # declared_at per (uri, prefix), matching the pre-order walk.
          def seed_namespaces(root)
            root.namespace_declarations_snapshot.each do |row|
              href = row[:href]
              next if href.nil? || href.empty?

              @complement.add_namespace_use(
                href,
                prefix: row[:prefix],
                declared_at: row[:path].empty? ? :root : :element,
              )
            end
          end

          def scan_document_node(node, location)
            case node
            when ::Leptris::XML::Comment
              @complement.add_document_residue(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :comment, text: node.content.to_s,
                  location: location, modeled: false
                ),
              )
            when ::Leptris::XML::ProcessingInstruction
              @complement.add_document_residue(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :processing_instruction,
                  name: node.name.to_s,
                  text: node.content.to_s.sub(/\A\s+/, ""),
                  location: location, modeled: false
                ),
              )
            when ::Leptris::XML::Text, ::Leptris::XML::CDATA
              text = node_text(node)
              return if blank_text?(text)

              @complement.add_document_residue(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :text, text: text, location: location, modeled: false,
                ),
              )
            end
          end

          def scan_element(node, tree, root: false)
            check_prefix(node)
            rows, content_rows, content_only = tree_info(tree)
            if content_only
              add_content_only_entries(node, tree) if root
              return nil
            end
            own = nil
            below = nil
            owner = root ? nil : node
            node.children.each do |child|
              outcome = scan_child(child, rows, content_rows, root: root,
                                                              owner: owner)
              below = :below if outcome == :below
              own = :own if outcome == :own
            end
            return nil unless own || below

            if root
              @complement.nested_residue! if below
            else
              attach_child_complement(node, tree, nested: below)
            end
            below || own
          end

          # Per-tree shape cache: rows, whether any row is a content row
          # and whether the tree is content-only are static for the
          # compiled tree, yet scan_element asked them again for every
          # source element carrying that tree (object profile: the rows
          # scan ran once per row in a repeated-row document).
          # The mapping's mixed_content?, not the engine flag (set for
          # every content row): a content-mapped, non-mixed element
          # owns its child nodes and captures no residue, as on the
          # interpretive lane (ComplementSupport.capture_element).
          def tree_info(tree)
            @tree_info ||= {}.compare_by_identity
            @tree_info[tree] ||= begin
              rows = tree ? (tree[:children] || []) : []
              content_rows = rows.any? { |row| row[:kind] == :content }
              mixed_content = tree && tree[:mixed_mapping]
              content_only = content_rows &&
                (!mixed_content ||
                  rows.none? { |row| row[:kind] != :content })
              [rows, content_rows, content_only].freeze
            end
          end

          def add_content_only_entries(node, tree)
            if tree && tree[:mixed_mapping]
              # A mixed content-only root owns no child element rules:
              # every element it does not model is residue, captured as
              # the interpretive lane captures it.
              node_entries_for(node, tree).each { |entry| add_root_entry(entry) }
              return
            end

            node.children.each do |child|
              next unless child.is_a?(::Leptris::XML::Text) ||
                child.is_a?(::Leptris::XML::CDATA)

              text = node_text(child)
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :text, name: "text", text: text, modeled: true,
                ),
              )
            end
          end

          def scan_child(child, rows, content_rows, root:, owner: nil)
            case child
            when ::Leptris::XML::Comment
              scan_comment(child, root: root, owner: owner)
            when ::Leptris::XML::ProcessingInstruction
              scan_pi(child, root: root, owner: owner)
            when ::Leptris::XML::Text, ::Leptris::XML::CDATA
              scan_text(child, content_rows, root: root, owner: owner)
            when ::Leptris::XML::Element
              scan_child_element(child, rows, root: root)
            end
          end

          def scan_comment(child, root:, owner: nil)
            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :comment, text: child.content.to_s, modeled: false,
                ),
              )
              nil
            elsif owner
              # Residue of the element whose node complement the hydrator
              # attaches to its instance.
              :own
            else
              add_clause(:complement_comments)
              nil
            end
          end

          def scan_pi(child, root:, owner: nil)
            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :processing_instruction,
                  name: child.name.to_s,
                  text: child.content.to_s.sub(/\A\s+/, ""),
                  modeled: false,
                ),
              )
              nil
            elsif owner
              :own
            else
              add_clause(:complement_processing_instructions)
              nil
            end
          end

          def scan_text(child, content_rows, root:, owner: nil)
            text = node_text(child)
            if content_rows
              if root && !text.empty?
                add_root_entry(
                  ::Lutaml::Model::Complement::Entry.new(
                    kind: :text, name: "text", text: text, modeled: true,
                  ),
                )
              end
              return nil
            end
            return nil if blank_text?(text)

            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: child.is_a?(::Leptris::XML::CDATA) ? :cdata : :text,
                  name: "text", text: text, modeled: false
                ),
              )
              nil
            elsif owner
              :own
            else
              add_clause(:complement_text_residue)
              nil
            end
          end

          def scan_child_element(child, rows, root:)
            check_prefix(child)
            row = matching_row(rows, child)
            if row.nil? || row[:kind] == :wildcard
              scan_unmatched_element(child, root: root)
              return nil
            end

            add_root_entry(root_entry_for(child)) if root
            if row[:plan]
              # A child plan delegating to a declared data class
              # (`model DataClass`) hydrates interpretively (the #1208
              # contract) and attaches its own complement there, so no
              # subtree scan or residue clause applies.
              tree = row[:plan]
              return :below if !tree[:declared_model] && scan_element(child, tree)
            elsif row[:deferred] == :ordered
              tree = ordered_child_tree(row)
              return :below if tree && !tree[:declared_model] &&
                scan_ordered_deferred(child, tree)
            elsif row[:kind] != :raw
              scan_subtree_for_comments(child)
            end
            nil
          end

          # An ordered child hydrates natively from its node. An element
          # the tree does not model, a processing instruction, or a
          # comment or text run below a modeled child that replays no
          # element_order of its own, are the residue of the instance
          # hydrated from +node+: each is captured on that instance's
          # complement, exactly as the interpretive lane captures it. An
          # ordered or mixed child replays its comments and text from
          # its element_order, so those carry no complement. +tree+ is
          # nil below an unmodeled element and where the child has no
          # plan of its own (a deferred island) — nothing is captured or
          # checked there: the interpretive machinery owns that subtree.
          #
          # Returns the complement attached for the node, or nil when the
          # subtree carries no residue.
          def scan_ordered_deferred(node, tree)
            rows = tree && (tree[:children] || [])
            return nil unless rows

            residue = false
            below = false
            node.children.each do |child|
              case child
              when ::Leptris::XML::ProcessingInstruction
                # An element_order replays comments and text, never a
                # processing instruction: it rides the node complement.
                residue = true
              when ::Leptris::XML::Element
                row = matching_row(rows, child)
                if row.nil? || row[:kind] == :wildcard
                  residue = true
                else
                  # A child plan delegating to a declared data class
                  # (`model DataClass`) hydrates interpretively (the
                  # #1208 contract) and captures its own complement; no
                  # subtree scan applies.
                  child_tree = ordered_child_tree(row)
                  if child_tree && !child_tree[:declared_model] &&
                      scan_ordered_deferred(child, child_tree)
                    below = true
                  end
                end
              when ::Leptris::XML::Comment
                residue ||= unreplayed_residue?(tree)
              when ::Leptris::XML::Text
                residue ||= unreplayed_text?(child, tree)
              end
            end
            return nil unless residue || below

            # Direct residue is the instance's own; residue below a
            # modeled child flags it as nested, on the instance and on
            # every ancestor (the interpretive lane's attach contract).
            @complement.nested_residue!
            attach_child_complement(node, tree, nested: below)
          end

          # Whether a comment or text run under the node is residue the
          # instance cannot replay: an ordered or mixed mapping replays
          # its element_order (comments and text included), and a
          # content-mapped element owns its child nodes outright (the
          # interpretive capture's early return).
          def unreplayed_residue?(tree)
            mapping = tree[:mapping]
            return false if mapping.nil? || ordered_mapping?(mapping)

            rules = mapping.mappings(tree[:mapping_register])
            rules.none?(&:content_mapping?) && !mapping.raw_mapping
          end

          def unreplayed_text?(child, tree)
            return false unless child.content.to_s.match?(/\S/)

            unreplayed_residue?(tree)
          end

          def ordered_mapping?(mapping)
            mapping.ordered? || mapping.mixed_content?
          end

          def ordered_child_tree(row)
            row[:plan] || row[:scan_tree] || deferred_tree(row)
          end

          # The ordered child's own tree when the row carries a compile key
          # instead of a tree: at a cycle point the child tree is still
          # being built at compile time, so it is resolved through the
          # compile cache at scan time (the outermost build has completed
          # by then), as the hydrator does (child_row_plans). Memoized per
          # row.
          def deferred_tree(row)
            @deferred_trees ||= {}.compare_by_identity
            return @deferred_trees[row] if @deferred_trees.key?(row)

            @deferred_trees[row] =
              if row[:child_type]
                PlanCompiler.compile(row[:child_type],
                                     row[:child_register])&.dig(:tree)
              end
          end

          # The complement of the instance hydrated natively from +node+,
          # for the hydrator to attach. +nested+ flags residue below a
          # modeled child of the instance.
          def attach_child_complement(node, tree, nested:)
            complement = capture_node_complement(node, tree)
            complement.nested_residue! if nested
            @child_complements[node] = complement
          end

          # The interpretive lane's ComplementSupport.capture_element,
          # read off the engine node instead of a wrapper tree: the same
          # entries in document order, the same namespace uses. A
          # content-mapped element owns its text runs and captures none;
          # a mixed-content mapping keeps its residue.
          def capture_node_complement(node, tree)
            complement = ::Lutaml::Model::Complement.new(format: :xml)
            collect_node_namespaces(complement, node)
            node_entries_for(node, tree).each do |entry|
              complement.add_entry(entry)
            end
            complement
          end

          # The direct-child entries the interpretive lane captures for
          # +node+, read off the engine node surface.
          def node_entries_for(node, tree)
            mapping = tree[:mapping]
            register = tree[:mapping_register]
            rules = mapping ? mapping.mappings(register) : []
            content_rule = rules.find(&:content_mapping?)
            raw_mapping = mapping&.raw_mapping
            return [] if (content_rule || raw_mapping) &&
              !mapping&.mixed_content?

            element_rules = rules.reject do |rule|
              rule.attribute? || rule.content_mapping? || rule.raw_mapping?
            end
            pi_targets = Array(mapping&.processing_instruction_mappings)
              .map { |pi| pi.target.to_s }
            node.children.filter_map do |child|
              node_child_entry(child, element_rules, content_rule,
                               raw_mapping, pi_targets)
            end
          end

          def node_child_entry(child, element_rules, content_rule,
                               raw_mapping, pi_targets)
            case child
            when ::Leptris::XML::Comment
              ::Lutaml::Model::Complement::Entry.new(
                kind: :comment, text: child.content.to_s, modeled: false,
              )
            when ::Leptris::XML::ProcessingInstruction
              target = child.name.to_s
              ::Lutaml::Model::Complement::Entry.new(
                kind: :processing_instruction,
                name: target,
                text: child.content.to_s.sub(/\A\s+/, ""),
                modeled: pi_targets.include?(target),
              )
            when ::Leptris::XML::Text
              node_text_entry(child, content_rule)
            when ::Leptris::XML::Element
              node_element_entry(child, element_rules, raw_mapping)
            end
          end

          def node_text_entry(child, content_rule)
            return nil if content_rule

            text = child.content.to_s
            return nil if blank_text?(text)

            cdata = child.cdata?
            ::Lutaml::Model::Complement::Entry.new(
              kind: cdata ? :cdata : :text,
              name: cdata ? "#cdata-section" : "text",
              text: text,
              raw: cdata ? "<![CDATA[#{text}]]>" : nil,
              modeled: false,
            )
          end

          def node_element_entry(child, element_rules, raw_mapping)
            name = child.name.to_s
            modeled = !!raw_mapping || element_rules.any? do |rule|
              ::Lutaml::Xml::ComplementSupport.rule_local_names(rule)
                .include?(name)
            end
            ns = child.namespace
            ::Lutaml::Model::Complement::Entry.new(
              kind: :element,
              name: name,
              namespace_uri: ns&.href,
              namespace_prefix: ns&.prefix,
              attributes: node_child_attributes(child),
              raw: modeled ? nil : node_child_xml(child),
              modeled: modeled,
            )
          end

          def node_child_attributes(child)
            attrs = nil
            child.attributes_snapshot.each do |name, value|
              next if name == "xmlns" || name.start_with?("xmlns:")

              (attrs ||= {})[name] = value
            end
            attrs
          end

          def blank_text?(text)
            BLANK_TEXT.match?(text)
          end

          def node_child_xml(child)
            child.to_xml
          rescue StandardError
            nil
          end

          # The interpretive collect_namespaces: the element's own
          # declarations, its own namespace, and the namespaces of its
          # direct children and their attributes.
          def collect_node_namespaces(complement, node)
            node.namespace_definitions.each do |definition|
              complement.add_namespace_use(definition.href,
                                           prefix: definition.prefix,
                                           declared_at: :root)
            end
            add_node_namespace(complement, node)
            node.children.each do |child|
              next unless child.is_a?(::Leptris::XML::Element)

              add_node_namespace(complement, child)
              child.attributes.each_value do |attr|
                add_node_attribute_namespace(complement, child, attr)
              end
            end
          end

          def add_node_namespace(complement, node)
            ns = node.namespace
            return unless ns

            complement.add_namespace_use(ns.href, prefix: ns.prefix,
                                                  declared_at: :element)
          end

          # A prefixed attribute's namespace: the engine resolves it
          # against the owning element's in-scope declarations.
          def add_node_attribute_namespace(complement, element, attr)
            prefix = attr.prefix
            return if prefix.nil? || prefix.empty?

            uri = attr.namespace_uri
            uri = element.namespaces["xmlns:#{prefix}"] if uri.nil? ||
              uri.empty?
            complement.add_namespace_use(uri, prefix: prefix,
                                              declared_at: :attribute)
          end

          def scan_unmatched_element(child, root:)
            if root
              # Wildcard rows capture these, but they are still residue
              # the model does not re-emit, so the complement carries them.
              ns = child.namespace
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :element,
                  name: child.name.to_s,
                  namespace_uri: ns&.href,
                  namespace_prefix: ns&.prefix,
                  attributes: node_child_attributes(child),
                  raw: child.to_xml,
                  modeled: false,
                ),
              )
              return
            end
            add_clause(:complement_unknown_children)
            scan_subtree_for_comments(child)
          end

          def scan_subtree_for_comments(node)
            node.children.each do |child|
              case child
              when ::Leptris::XML::Comment
                add_clause(:complement_comments)
              when ::Leptris::XML::ProcessingInstruction
                add_clause(:complement_processing_instructions)
              when ::Leptris::XML::Element
                check_prefix(child)
                scan_subtree_for_comments(child)
              end
            end
          end

          def matching_row(rows, child)
            name = child.name.to_s
            entry = row_index(rows)[name]
            entry && (entry[1] || entry[0])
          end

          # First matching row per name, and the first plan-bearing
          # matching row (a plan row wins over an earlier plan-less
          # sibling, as `rows.select { ... }.find(&:plan) || matches.first`
          # did). Built once per rows array so every child element of a
          # parent does not rescan the whole rule list or allocate an
          # intermediate matches Array.
          def row_index(rows)
            @row_index ||= {}.compare_by_identity
            @row_index[rows] ||= begin
              index = {}
              rows.each do |row|
                next if row[:kind] == :content

                name = row[:name].to_s
                entry = index[name] ||= [nil, nil]
                entry[0] ||= row
                entry[1] ||= row if row[:plan]
              end
              index
            end
          end

          def root_entry_for(child)
            ns = child.namespace
            ::Lutaml::Model::Complement::Entry.new(
              kind: :element,
              name: child.name.to_s,
              namespace_uri: ns&.href,
              namespace_prefix: ns&.prefix,
              attributes: node_child_attributes(child),
              modeled: true,
            )
          end

          def add_root_entry(entry)
            @complement.add_entry(entry)
          end

          def node_text(node)
            if node.is_a?(::Leptris::XML::Text)
              node.text.to_s
            else
              node.content.to_s
            end
          end

          def check_prefix(node)
            prefix = node.prefix.to_s
            return if prefix.empty?
            return if @expected_prefixes[prefix]

            add_clause(:complement_prefix_spelling)
          end

          def expected_prefixes(tree)
            prefixes = { "xml" => true, "xsi" => true }
            walk = lambda do |node_tree|
              return unless node_tree

              ns = node_tree[:ns]
              if ns.is_a?(::Hash) && ns[:prefix]
                prefixes[ns[:prefix].to_s] = true
              end
              (node_tree[:children] || []).each do |row|
                row_ns = row[:ns]
                if row_ns.is_a?(::Hash) && row_ns[:prefix]
                  prefixes[row_ns[:prefix].to_s] = true
                end
                walk.call(row[:plan]) if row[:plan]
              end
            end
            walk.call(tree)
            prefixes
          end

          def add_clause(clause)
            return if @seen_clauses[clause]

            @seen_clauses[clause] = true
            @clauses << clause
          end
        end
      end
    end
  end
end
