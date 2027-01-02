# frozen_string_literal: true

module Lutaml
  module Xml
    module Adapter
      # Class methods for parsing XML input.
      #
      # Extracted from BaseAdapter — parsing is a distinct lifecycle phase
      # with no instance state dependency.
      #
      # The engine contract the parse boundary reads (the moxml adapter
      # class, the parse-error class, the empty-document error shape)
      # resolves through the adapter's seams — MoxmlAdapter answers
      # from its ENGINE_CONFIGS per serving engine.
      module XmlParser
        def parse(xml, options = {})
          Lutaml::Xml.configure_moxml!
          parse_encoding = encoding(xml, options)
          raw_xml = xml
          xml = normalize_xml_for_parse(xml)
          parsed = parse_with_moxml(xml, parse_encoding,
                                    strict: options[:strict])
          root_element = parsed.root

          raise_empty_document_error(parsed.parse_errors) if root_element.nil?

          root = parsed_element_class.new(root_element)
          doc_pis = extract_document_processing_instructions(parsed)
          root.processing_instructions = doc_pis unless doc_pis.empty?
          root.document_residue = extract_document_residue(parsed)
          new(root, parse_encoding, **parse_document_options(raw_xml))
        end

        private

        def normalize_xml_for_parse(xml)
          return xml unless xml.is_a?(String)
          return xml if xml.encoding == Encoding::UTF_8 && xml.valid_encoding?

          if xml.encoding == Encoding::ASCII_8BIT
            normalized_xml = xml.dup
            normalized_xml.force_encoding(Encoding::UTF_8)
            return normalized_xml if normalized_xml.valid_encoding?
          end

          xml.encode(Encoding::UTF_8,
                     invalid: :replace,
                     undef: :replace,
                     replace: "?")
        end

        # strict: the engine raises on malformed input instead of
        # recovering a best-effort tree (what a `from_xml(strict: true)`
        # caller asks for; the leptris plan lane parses strictly anyway).
        def parse_with_moxml(xml, parse_encoding, strict: nil)
          parse_error_class = parse_error_class_or_nil
          moxml_options = { encoding: parse_encoding }
          moxml_options[:strict] = true if strict
          unless parse_error_class
            return moxml_adapter_class.parse(xml, **moxml_options)
          end

          begin
            moxml_adapter_class.parse(xml, **moxml_options)
          rescue parse_error_class => e
            raise Lutaml::Model::InvalidFormatError.new(:xml, e.message)
          end
        end

        def parse_document_options(xml)
          {
            doctype: extract_doctype_from_xml(xml),
            xml_declaration: DeclarationHandler.extract_xml_declaration(xml),
          }
        end

        # Document-level residue outside the root element (editing rung 1):
        # comments, processing instructions and non-whitespace text
        # before or after the root, carried on the root element so the
        # model's complement can re-emit them on put.
        def extract_document_residue(moxml_doc)
          residue = []
          seen_root = false
          moxml_doc.children.each do |child|
            if child.is_a?(Moxml::Element) && !seen_root
              seen_root = true
              next
            end
            entry = document_residue_entry(child, seen_root)
            residue << entry if entry
          end
          residue.empty? ? nil : residue
        end

        def document_residue_entry(child, seen_root)
          location = seen_root ? :after_root : :before_root
          case child
          when Moxml::Comment
            { kind: :comment, text: child.content.to_s, location: location }
          when Moxml::ProcessingInstruction
            return nil if declaration_processing_instruction?(child)

            { kind: :processing_instruction, name: child.target.to_s,
              text: child.content.to_s.sub(/\A\s+/, ""), location: location }
          when Moxml::Text
            text = child.content.to_s
            return nil if text.strip.empty?

            { kind: :text, text: text, location: location }
          end
        end

        def raise_empty_document_error(parse_errors = nil)
          message = empty_document_error_message
          if parse_errors && !parse_errors.empty?
            message += " (the XML engine reported: #{parse_errors.join('; ')})"
          end

          case empty_document_error_type
          when :parse_exception
            require "rexml/document"
            raise REXML::ParseException.new(message)
          else
            raise Lutaml::Model::InvalidFormatError.new(:xml, message)
          end
        end
      end
    end
  end
end
