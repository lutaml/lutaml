# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # Serialization options shared by the DOM and native emission lanes
      # of the plan fast path, and the final document framing (entity
      # restoration, XML declaration, line endings, encoding) that both
      # lanes answer with.
      #
      # The option semantics mirror the interpretive XML writer
      # (lib/lutaml/xml/adapter/xml_serializer.rb and
      # lib/lutaml/xml/builder/base.rb) so a serialization through the
      # plan lane is byte-identical to the interpretive lane for the
      # supported option shapes:
      #   - declaration: true / false / String (version) / :preserve
      #   - encoding and parse_encoding (destination encoding + prolog)
      #   - indent (default 2, the interpretive writer's default)
      #   - escape_entities (character data vs legacy entity passthrough)
      #   - standalone (with a declared prolog)
      #   - line_ending
      #   - pretty (the blank-namespace sibling rule, existing behavior)
      module DocumentOutput
        # Parsed, normalized serialization options for one emission.
        class Options
          attr_reader :indent, :encoding, :declaration_version,
                      :declaration_encoding, :declaration_standalone,
                      :line_ending

          def initialize(options = nil, pretty: false)
            @options = options || {}
            @pretty = pretty || (@options[:pretty] ? true : false)
            @escape_entities = @options[:escape_entities] ? true : false
            @indent = @options.key?(:indent) ? @options[:indent] : 2
            @line_ending = @options.key?(:line_ending) ? @options[:line_ending] : "\n"
            @encoding = determine_encoding
            @include_declaration = declaration_requested?
            @force_declaration = false
            if @include_declaration
              @declaration_version = declaration_version_value
              @declaration_encoding = declaration_encoding_value
              @declaration_standalone = declaration_standalone_value
            elsif @options[:encoding] && !@options[:encoding].nil?
              @force_declaration = true
              @declaration_version = "1.0"
              @declaration_encoding = @encoding || "UTF-8"
              @declaration_standalone = nil
            end
          end

          def pretty?
            @pretty
          end

          def escape_entities?
            @escape_entities
          end

          def declaration?
            @include_declaration || @force_declaration
          end

          # Character-data text for a plan-emitted text node: the
          # interpretive writer's text_content_for_xml contract —
          # escape_entities keeps the text literal (the writer escapes
          # it), the default preprocesses non-standard entity
          # references into markers that #finalize restores.
          def text(value)
            string = value.to_s
            return string if @escape_entities

            ::Moxml.preprocess_entities(string)
          end

          # Frame a serialized root element into the final output
          # string: restore entity markers when the legacy passthrough
          # is active, build the XML declaration through the document
          # model, apply the line ending, and transcode to the
          # requested encoding.
          def finalize(root_xml, doc)
            # Entity markers are always restored: regular text only
            # carries them when escape_entities is off, while raw
            # fragments adopt named entities as markers regardless of
            # the text-escaping option; with escape_entities on and no
            # markers the restore is an identity pass.
            xml = ::Moxml.restore_entities(root_xml)
            if declaration?
              doc.xml_version = @declaration_version.to_s
              if @declaration_encoding
                doc.xml_encoding = @declaration_encoding.to_s
              end
              doc.xml_standalone = @declaration_standalone unless
                @declaration_standalone.nil?
              xml = "#{doc.declaration}\n#{xml}\n"
            end
            xml = apply_line_ending(xml)
            return xml unless @encoding && xml.encoding.to_s != @encoding

            xml.encode(@encoding)
          end

          private

          # The interpretive writer's determine_encoding precedence:
          # an explicit :encoding key (even nil) wins, then
          # :parse_encoding, then "UTF-8".
          def determine_encoding
            if @options.key?(:encoding)
              @options[:encoding]
            elsif @options.key?(:parse_encoding)
              @options[:parse_encoding]
            else
              "UTF-8"
            end
          end

          # DeclarationHandler#should_include_declaration? over a
          # constructed instance (the plan gate keeps :xml_declaration
          # on the interpretive lane, so no parsed declaration state
          # reaches here).
          def declaration_requested?
            return false unless @options.key?(:declaration)

            case @options[:declaration]
            when true, ::String
              true
            else
              false
            end
          end

          def declaration_version_value
            value = @options[:declaration]
            value.is_a?(::String) ? value : "1.0"
          end

          # The builder's declaration encoding: an explicit :encoding
          # value overrides it; otherwise the default "UTF-8" applies
          # (no parsed declaration is present on this lane).
          def declaration_encoding_value
            if @options.key?(:encoding) && @encoding
              @encoding
            else
              "UTF-8"
            end
          end

          # XmlSerializer#standalone_value reduced to the declaration's
          # boolean: "yes" => true, "no" => false. :preserve keeps the
          # parsed declaration's standalone (none on this lane).
          def declaration_standalone_value
            return nil unless @options.key?(:standalone)

            case @options[:standalone]
            when true, "yes"
              true
            when false, "no"
              false
            end
          end

          def apply_line_ending(xml)
            ending = @line_ending
            return xml if ending == "\n" || !xml.include?("\n")

            xml.gsub(/\r?\n/, ending)
          end
        end
      end
    end
  end
end
