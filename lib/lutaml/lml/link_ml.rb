# frozen_string_literal: true

module Lutaml
  module Lml
    # LinkML import/export bridge (lutaml/lutaml#2104).
    #
    # Import reads a LinkML YAML schema and emits LML source text that
    # compiles with Lutaml::Lml.compile; export reads LML (source,
    # path, Document or LoadedModel) and emits a LinkML YAML schema.
    # Every conversion returns an Interop::Result carrying a
    # machine-readable Interop::Report: unsupported constructs are
    # refused or reported, never silently dropped.
    module LinkMl
      autoload :Importer, "#{__dir__}/link_ml/importer"
      autoload :Exporter, "#{__dir__}/link_ml/exporter"

      module_function

      # Convert a LinkML schema into LML model source text.
      #
      # @param source [String, Pathname, IO, Hash] LinkML YAML text, a
      #   path, an IO, or an already-parsed schema hash
      # @param model_name [String, nil] overrides the LML `models` name
      # @param strict [Boolean] raise UnsupportedConstructError when the
      #   schema uses constructs the bridge refuses or maps lossily
      # @return [Interop::Result]
      def import(source, model_name: nil, strict: false)
        report = Interop::Report.new(
          direction: "import", source_format: "linkml", target_format: "lml",
        )
        importer = Importer.new(source, model_name: model_name, report: report)
        schema = importer.import
        output = Interop::LmlEmitter.new(schema).emit
        Interop.raise_if_strict!(report, strict)
        Interop::Result.new(
          output: output, report: report, direction: "import",
          source_format: "linkml", target_format: "lml"
        )
      end

      # Convert LML model declarations into a LinkML YAML schema.
      #
      # @param source [String, Pathname, IO, Document, LoadedModel]
      # @param name [String, nil] overrides the LinkML schema `name`
      # @param strict [Boolean] raise UnsupportedConstructError on
      #   refused/lossy findings
      # @return [Interop::Result]
      def export(source, name: nil, strict: false)
        report = Interop::Report.new(
          direction: "export", source_format: "lml", target_format: "linkml",
        )
        documents = Interop::SourceResolver.documents(source)
        schema = Interop::LmlReader.new(documents, report: report).read
        output = Exporter.new(schema, report: report, name: name).export
        Interop.raise_if_strict!(report, strict)
        Interop::Result.new(
          output: output, report: report, direction: "export",
          source_format: "lml", target_format: "linkml"
        )
      end
    end
  end
end
