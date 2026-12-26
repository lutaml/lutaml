# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # SOTA Rung 1 on the compiled (leptris) lane: inspect the parsed
      # engine document against the compiled plan before hydrating.
      #
      # Root-level residue (unknown children, comments, processing
      # instructions, unmodeled text runs, document-level nodes) is
      # threaded: the scanner captures it into the complement attached
      # to the hydrated root, and a later put that must merge the
      # complement records the capability clause(s) and uses the
      # interpretive serializer. Residue nested inside a modeled child
      # the scanner cannot attach to that child's complement — or a
      # prefix spelling the plan emission would canonicalize — records
      # the exact clause and the interpretive lane parses the document
      # instead (PLAN_COMPILE_STATS names the clause).
      #
      # A clean document gets a metadata complement (namespaces seen,
      # prefix spellings, direct-child order entries) attached to the
      # hydrated root, so `from_xml` always yields model + complement.
      module ComplementScanner
        Report = ::Struct.new(:clauses, :complement, keyword_init: true) do
          def residue?
            !clauses.empty?
          end
        end

        class << self
          def scan(document, plan)
            scanner = Scanner.new(plan)
            scanner.scan_document(document)
            Report.new(clauses: scanner.clauses,
                       complement: scanner.complement)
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
        # residue / prefix mismatch) and builds the complement attached
        # to the hydrated root.
        class Scanner
          attr_reader :clauses, :complement

          def initialize(plan)
            @plan = plan
            @tree = plan[:tree]
            @expected_prefixes = expected_prefixes(@tree)
            @clauses = []
            @seen_clauses = {}
            @complement = ::Lutaml::Model::Complement.new(format: :xml)
          end

          def scan_document(document)
            seen_root = false
            document.children.each do |child|
              if !seen_root && child.is_a?(::Leptris::XML::Element)
                seen_root = true
                scan_element(child, @tree, root: true)
              else
                scan_document_node(child,
                                   seen_root ? :after_root : :before_root)
              end
            end
          end

          private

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
              return if text.strip.empty?

              @complement.add_document_residue(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :text, text: text, location: location, modeled: false,
                ),
              )
            end
          end

          def scan_element(node, tree, root: false)
            add_namespace_metadata(node, root: root)
            check_prefix(node)
            rows = tree ? (tree[:children] || []) : []
            content_rows = rows.any? { |row| row[:kind] == :content }
            # The mapping's mixed_content?, not the engine flag (set for
            # every content row): a content-mapped, non-mixed element
            # owns its child nodes and captures no residue, as on the
            # interpretive lane (ComplementSupport.capture_element).
            mixed_content = tree && tree[:mixed_mapping]
            content_only = content_rows &&
              (!mixed_content ||
                rows.none? { |row| row[:kind] != :content })
            if content_only
              add_content_only_entries(node) if root
              return
            end
            node.children.each do |child|
              scan_child(child, rows, content_rows, root: root)
            end
          end

          def add_content_only_entries(node)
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

          def scan_child(child, rows, content_rows, root:)
            case child
            when ::Leptris::XML::Comment
              scan_comment(child, root: root)
            when ::Leptris::XML::ProcessingInstruction
              scan_pi(child, root: root)
            when ::Leptris::XML::Text, ::Leptris::XML::CDATA
              scan_text(child, content_rows, root: root)
            when ::Leptris::XML::Element
              scan_child_element(child, rows, root: root)
            end
          end

          def scan_comment(child, root:)
            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :comment, text: child.content.to_s, modeled: false,
                ),
              )
            else
              add_clause(:complement_comments)
            end
          end

          def scan_pi(child, root:)
            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: :processing_instruction,
                  name: child.name.to_s,
                  text: child.content.to_s.sub(/\A\s+/, ""),
                  modeled: false,
                ),
              )
            else
              add_clause(:complement_processing_instructions)
            end
          end

          def scan_text(child, content_rows, root:)
            text = node_text(child)
            if content_rows
              if root && !text.empty?
                add_root_entry(
                  ::Lutaml::Model::Complement::Entry.new(
                    kind: :text, name: "text", text: text, modeled: true,
                  ),
                )
              end
              return
            end
            return if text.strip.empty?

            if root
              add_root_entry(
                ::Lutaml::Model::Complement::Entry.new(
                  kind: child.is_a?(::Leptris::XML::CDATA) ? :cdata : :text,
                  name: "text", text: text, modeled: false
                ),
              )
            else
              add_clause(:complement_text_residue)
            end
          end

          def scan_child_element(child, rows, root:)
            add_namespace_metadata(child)
            check_prefix(child)
            row = matching_row(rows, child)
            if row.nil? || row[:kind] == :wildcard
              scan_unmatched_element(child, root: root)
              return
            end

            add_root_entry(root_entry_for(child)) if root
            if row[:plan]
              scan_element(child, row[:plan])
            elsif row[:deferred] == :ordered
              scan_ordered_deferred(child,
                                    row[:scan_tree] || deferred_tree(row))
            elsif row[:kind] != :raw
              scan_subtree_for_comments(child)
            end
          end

          # An ordered child hydrates natively from its node and gets no
          # complement; its element_order replays comments and text, but
          # a processing instruction anywhere below it would be dropped
          # on put (sts-ruby #1977), so it takes the interpretive lane.
          # So does an element its tree does not model: native hydration
          # drops it, where the interpretive lane keeps it. +tree+ is nil
          # below an unmodeled element and at a cycle point (the row has
          # no tree to check against).
          def scan_ordered_deferred(node, tree)
            rows = tree && (tree[:children] || [])
            node.children.each do |child|
              case child
              when ::Leptris::XML::ProcessingInstruction
                add_clause(:complement_processing_instructions)
              when ::Leptris::XML::Element
                scan_ordered_deferred(child,
                                      ordered_child_tree(rows, child))
              end
            end
          end

          def ordered_child_tree(rows, child)
            return nil unless rows

            row = matching_row(rows, child)
            if row.nil? || row[:kind] == :wildcard
              add_clause(:complement_unknown_children)
              return nil
            end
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
                add_namespace_metadata(child)
                check_prefix(child)
                scan_subtree_for_comments(child)
              end
            end
          end

          def matching_row(rows, child)
            name = child.name.to_s
            matches = rows.select do |row|
              row[:kind] != :content && row[:name].to_s == name
            end
            return nil if matches.empty?

            matches.find { |row| row[:plan] } || matches.first
          end

          def root_entry_for(child)
            ns = child.namespace
            ::Lutaml::Model::Complement::Entry.new(
              kind: :element,
              name: child.name.to_s,
              namespace_uri: ns&.href,
              namespace_prefix: ns&.prefix,
              attributes: nil,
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

          def add_namespace_metadata(node, root: false)
            declared_at = root ? :root : :element
            ns = node.namespace
            if ns&.href && !ns.href.empty?
              @complement.add_namespace_use(
                ns.href, prefix: ns.prefix, declared_at: declared_at
              )
            end

            node.namespace_definitions.each do |definition|
              href = definition.href
              next if href.nil? || href.to_s.empty?

              @complement.add_namespace_use(
                href, prefix: definition.prefix, declared_at: declared_at
              )
            end
          end

          def check_prefix(node)
            prefix = node.prefix
            return if prefix.nil? || prefix.to_s.empty?
            return if @expected_prefixes[prefix.to_s]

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
