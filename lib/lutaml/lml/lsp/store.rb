# frozen_string_literal: true

module Lutaml
  module Lml
    module Lsp
      # The open-document store. Every change reparses the full text
      # (full-document sync) and recomputes diagnostics.
      class Store
        Entry = Struct.new(:uri, :text, :version, :model, :diagnostics,
                           keyword_init: true)

        def initialize
          @entries = {}
        end

        def open(uri:, text:, version: nil)
          entry = Entry.new(uri: uri, text: text, version: version)
          parse(entry)
          @entries[uri] = entry
        end

        def change(uri:, text:, version: nil)
          entry = @entries[uri]
          return nil unless entry

          entry.text = text
          entry.version = version
          parse(entry)
          entry
        end

        def close(uri)
          @entries.delete(uri)
        end

        def [](uri)
          @entries[uri]
        end

        private

        def parse(entry)
          path = Conversions.uri_to_path(entry.uri)
          entry.model = Lutaml::Lml.parse_document(entry.text, resolve_includes: false)
          entry.model.source_path = path
          IncludeResolver.resolve(entry.model) unless entry.model.include_paths.empty?
          entry.diagnostics = Validator.diagnostics(entry.model)
        rescue ::Lutaml::Lml::IncludeResolver::Error => e
          entry.model = nil
          entry.diagnostics = [
            Diagnostic.build(
              "parse/LML-003",
              message: e.message.lines.first.to_s.strip,
              file: path,
            ),
          ]
        rescue Lutaml::Lml::Error => e
          entry.model = nil
          entry.diagnostics = [Linter.diagnostic_for(e, path)]
        end
      end
    end
  end
end
