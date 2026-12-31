# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # Reconstructs element_order for ordered/mixed models from the
      # leptris node surface in one native pass, mirroring the
      # interpretive AdapterElement#order contract: text runs, CDATA,
      # comments, PIs, and element entries (local name + namespace
      # uri/prefix) in document order, frozen like the interpretive
      # product.
      module PlanOrder
        TEXT_MARKER = "text"
        CDATA_MARKER = "#cdata-section"
        COMMENT_MARKER = "comment"

        # The per-parse intern table's entry ceiling: names, namespace
        # URIs, prefixes and short text runs repeat across millions of
        # entries on large documents; the table collapses them to
        # distinct strings so the summaries retain one copy instead of
        # one FFI mint per child. Only strings up to INTERN_LIMIT are
        # interned — longer text is document data and stays un-interned
        # to keep the table bounded.
        INTERN_LIMIT = 32

        # Entries for repeated short text runs (indentation whitespace
        # between pretty-printed elements above all) are immutable and
        # frozen by build; sharing one frozen Element per distinct text
        # in the per-parse intern table removes an Element allocation
        # per whitespace run (object profile: Text entries 10,005 of
        # 17,505 PlanOrder.entry_for allocations across 5 parses).
        TEXT_ENTRY_CACHE_KEY = :__lutaml_plan_order_text_entries__
        CDATA_ENTRY_CACHE_KEY = :__lutaml_plan_order_cdata_entries__
        EMPTY_ORDER = [].freeze

        class << self
          def build(node, intern = {})
            # A childless element (the common leaf: attribute-only or
            # empty scalar element) records the same frozen empty summary
            # as the interpretive lane without materializing the engine's
            # children batch — one null-probe FFI call instead.
            return EMPTY_ORDER if node.is_a?(::Leptris::XML::Element) &&
              node.child.nil?

            node.children.filter_map { |child| entry_for(child, intern) }
              .each(&:freeze).freeze
          end

          private

          def intern_string(intern, value)
            return value if value.nil?

            intern[value] ||= value
          end

          def entry_for(child, intern)
            case child
            when ::Leptris::XML::CDATA
              shared_text_entry(intern, child.content, :cdata)
            when ::Leptris::XML::Text
              shared_text_entry(intern, child.text, :text)
            when ::Leptris::XML::Comment
              Element.new("Comment", COMMENT_MARKER,
                          text_content: child.content, node_type: :comment)
            when ::Leptris::XML::ProcessingInstruction
              Element.new("ProcessingInstruction", child.name,
                          text_content: child.content.to_s.sub(/\A\s+/, ""),
                          node_type: :processing_instruction)
            when ::Leptris::XML::Element
              ns = child.namespace
              # Leptris::XML::Namespace is a single object (href/prefix),
              # not the Nokogiri-style prefix hash — hash accessors blow
              # up ordered+namespaced plan parses.
              Element.new("Element", intern_string(intern, child.name),
                          node_type: :element,
                          namespace_uri: intern_string(intern, ns&.href),
                          namespace_prefix: intern_string(intern, ns&.prefix),
                          attributes: entry_attributes(child, intern))
            end
          end

          # A Text/CDATA order entry for +text+. Short runs are looked up
          # in the per-parse intern table and the frozen Element for that
          # text is shared across the parse; long runs are document data
          # and stay un-interned and unshared.
          def shared_text_entry(intern, text, node_type)
            marker = node_type == :cdata ? CDATA_MARKER : TEXT_MARKER
            if text.length > INTERN_LIMIT
              return Element.new("Text", marker,
                                 text_content: text, node_type: node_type)
            end

            text = intern_string(intern, text)
            key = if node_type == :cdata
                    CDATA_ENTRY_CACHE_KEY
                  else
                    TEXT_ENTRY_CACHE_KEY
                  end
            cache = (intern[key] ||= {})
            cache[text] ||= Element.new("Text", marker,
                                        text_content: text,
                                        node_type: node_type).freeze
          end

          # The child's attributes by their written (possibly prefixed)
          # name, as XmlElement#order_entry_attributes records them:
          # same-name entries under different `when_attribute`
          # discriminators route back to their rule on ordered
          # serialization by these (lutaml-model#88). Namespace
          # declarations are not attributes. nil for attribute-less
          # children keeps the common entry allocation-free.
          def entry_attributes(child, intern)
            attrs = nil
            child.attributes_snapshot.each do |name, value|
              next if name == "xmlns" || name.start_with?("xmlns:")

              (attrs ||= {})[intern_string(intern, name)] = value
            end
            attrs&.freeze
          end
        end
      end
    end
  end
end
