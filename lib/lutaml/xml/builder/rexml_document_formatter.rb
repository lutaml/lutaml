# frozen_string_literal: true

require "rexml/document"
require "moxml/adapter/customized_rexml"

module Lutaml
  module Xml
    module Builder
      # Formats a REXML document in document order with moxml's own
      # REXML formatter.
      #
      # moxml's REXML adapter writes every document-level Comment/PI
      # before the root element (lib/moxml/adapter/rexml.rb), so epilog
      # residue is serialized in the prolog and a doctype added after
      # the root renders after the root. The formatter moxml's adapter
      # uses for elements walks a document's children in order; this
      # subclass adds the declaration (when requested) and doctype
      # before them, keeping the adapter's element formatting.
      class RexmlDocumentFormatter <
        Moxml::Adapter::CustomizedRexml::Formatter
        def initialize(declaration: true, declaration_encoding: nil, **options)
          super(**options)
          @include_declaration = declaration
          @declaration_encoding = declaration_encoding
        end

        def write_document(node, output)
          if @include_declaration && node.xml_decl
            decl = node.xml_decl
            # moxml's Rexml#serialize overrides the declaration encoding
            # with the serialize option (the context's default encoding).
            decl.encoding = @declaration_encoding if @declaration_encoding
            write_declaration(decl, output)
          end
          write_doctype(node.doctype, output) if node.doctype

          node.children.each do |child|
            next if child.is_a?(::REXML::XMLDecl) ||
              child.is_a?(::REXML::DocType)

            write(child, output)
          end
        end
      end
    end
  end
end
