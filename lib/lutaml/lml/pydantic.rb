# frozen_string_literal: true

require "pathname"
require "stringio"

module Lutaml
  module Lml
    # Pydantic v2 import/export bridge (lutaml/lutaml#2104).
    #
    # Import accepts either Pydantic v2 Python model source or Pydantic
    # v2 JSON Schema output (`model_json_schema()`), and emits LML
    # source text that compiles with Lutaml::Lml.compile. Export emits
    # Pydantic v2 Python model source or Pydantic-style JSON Schema.
    # Every conversion returns an Interop::Result with a
    # machine-readable Interop::Report.
    module Pydantic
      autoload :PythonAst, "#{__dir__}/pydantic/python_ast"
      autoload :PythonImporter, "#{__dir__}/pydantic/python_importer"
      autoload :PythonExporter, "#{__dir__}/pydantic/python_exporter"
      autoload :JsonSchemaImporter, "#{__dir__}/pydantic/json_schema_importer"
      autoload :JsonSchemaExporter, "#{__dir__}/pydantic/json_schema_exporter"

      FORMATS = %i[python json_schema].freeze

      module_function

      # Convert Pydantic v2 Python source or JSON Schema into LML.
      #
      # @param source [String, Pathname, IO, Hash] Python source, a
      #   JSON Schema Hash, a path, or an IO
      # @param model_name [String, nil] LML `models` name
      # @param strict [Boolean] raise UnsupportedConstructError on
      #   refused/lossy findings
      # @return [Interop::Result]
      def import(source, model_name: nil, strict: false)
        report = Interop::Report.new(
          direction: "import", source_format: "pydantic", target_format: "lml",
        )
        payload, kind = read_input(source)
        schema = if kind == :json_schema
                   JsonSchemaImporter.new(
                     payload, model_name: model_name, report: report
                   ).import
                 else
                   PythonImporter.new(
                     payload, model_name: model_name, report: report
                   ).import
                 end
        output = Interop::LmlEmitter.new(schema).emit
        Interop.raise_if_strict!(report, strict)
        Interop::Result.new(
          output: output, report: report, direction: "import",
          source_format: "pydantic", target_format: "lml"
        )
      end

      # Convert LML declarations into Pydantic v2 Python source
      # (`format: :python`, default) or Pydantic-style JSON Schema
      # (`format: :json_schema`).
      #
      # @param source [String, Pathname, IO, Document, LoadedModel]
      # @param name [String, nil] overrides the generated model module
      #   header comment / JSON Schema title
      # @param format [Symbol] :python or :json_schema
      # @param root [String, nil] JSON Schema root class name
      # @param strict [Boolean] raise UnsupportedConstructError on
      #   refused/lossy findings
      # @return [Interop::Result]
      def export(source, name: nil, format: :python, root: nil, strict: false)
        format = format.to_sym
        unless FORMATS.include?(format)
          raise ArgumentError,
                "unknown Pydantic export format #{format.inspect}; " \
                "expected :python or :json_schema"
        end

        target = format == :python ? "pydantic-python" : "pydantic-json-schema"
        report = Interop::Report.new(
          direction: "export", source_format: "lml", target_format: target,
        )
        documents = Interop::SourceResolver.documents(source)
        schema = Interop::LmlReader.new(documents, report: report).read
        output = if format == :python
                   PythonExporter.new(schema, report: report, name: name).export
                 else
                   JsonSchemaExporter.new(schema, report: report, name: name,
                                                  root: root).export
                 end
        Interop.raise_if_strict!(report, strict)
        Interop::Result.new(
          output: output, report: report, direction: "export",
          source_format: "lml", target_format: target
        )
      end

      # Convenience for the JSON Schema output path.
      def export_json_schema(source, name: nil, root: nil, strict: false)
        export(source, name: name, format: :json_schema, root: root,
                       strict: strict)
      end

      # Read the source into [payload, kind]. Strings that start with
      # `{` (after whitespace) are Pydantic JSON Schema text; hashes are
      # JSON Schema; everything else is Python model source.
      def read_input(source)
        case source
        when ::Hash then [deep_stringify(source), :json_schema]
        when Pathname then detect_content(File.read(source.to_s))
        when String
          text = read_string(source)
          detect_content(text)
        when File, StringIO then detect_content(source.read)
        else
          raise ArgumentError,
                "cannot read Pydantic input from #{source.class}; expected " \
                "String, Pathname, IO, or Hash"
        end
      end

      def read_string(text)
        single_line = !text.include?("\n") && !text.include?("{")
        single_line && File.file?(text) ? File.read(text) : text
      end

      def detect_content(text)
        stripped = text.to_s.lstrip
        if stripped.start_with?("{")
          [Lutaml::Model::Config.adapter_for(:json).parse(stripped), :json_schema]
        else
          [text.to_s, :python]
        end
      rescue StandardError => e
        raise ArgumentError, "invalid JSON Schema input: #{e.message}"
      end

      def deep_stringify(node)
        case node
        when ::Hash
          node.each_with_object({}) do |(key, value), out|
            out[key.to_s] = deep_stringify(value)
          end
        when Array then node.map { |item| deep_stringify(item) }
        else node
        end
      end
    end
  end
end
