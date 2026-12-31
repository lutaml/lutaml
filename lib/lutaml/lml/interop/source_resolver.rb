# frozen_string_literal: true

require "pathname"
require "stringio"

module Lutaml
  module Lml
    module Interop
      # Resolves an LML source (text, path, IO, parsed Document, or a
      # LoadedModel/CompiledModel) to the documents the LML reader
      # consumes. Path detection matches the other LML importers: a
      # single-line string that names an existing file is a path,
      # everything else is source text.
      module SourceResolver
        module_function

        # @param input [String, Pathname, IO, Document, LoadedModel, Array]
        # @return [Array<Lutaml::Lml::Document>]
        def documents(input)
          case input
          when Array
            input.flat_map { |entry| documents(entry) }
          when Document
            [input]
          when LoadedModel
            loaded_documents(input)
          when Pathname
            [parse_file(input.to_s)]
          when String
            path = single_line_path(input)
            path ? [parse_file(path)] : [Lutaml::Lml.parse_document(input)]
          when File, StringIO
            [Lutaml::Lml.parse_document(input)]
          else
            raise ArgumentError,
                  "cannot read LML from #{input.class}; expected String, " \
                  "Pathname, IO, Lutaml::Lml::Document, or LoadedModel"
          end
        end

        def from_model(input, report: nil, location: "$")
          documents(input)
        rescue ArgumentError => e
          report&.add(
            construct: "lml source",
            location: location,
            disposition: "refused",
            detail: e.message,
          )
          []
        end

        def loaded_documents(model)
          docs = Array(model.documents)
          return docs unless docs.empty?

          raise ArgumentError,
                "the loaded model carries no LML documents to convert"
        end

        def single_line_path(text)
          return nil if text.include?("\n") || text.include?("{")
          return nil unless File.file?(text)

          text
        end

        def parse_file(path)
          File.open(path) { |file| Lutaml::Lml.parse_document(file) }
        end
      end
    end
  end
end
