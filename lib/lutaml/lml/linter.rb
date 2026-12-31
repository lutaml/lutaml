# frozen_string_literal: true

module Lutaml
  module Lml
    # Source-level linting shared by `lutaml lml lint`, the formatter's
    # `--check` mode, and the language server. A broken document never
    # raises: parse failures come back as structured Diagnostics.
    #
    # The lint rules are:
    #   - parse and include resolution (parse/LML-001..003)
    #   - document model validation (validation/LML-V01..V11, contract warnings)
    #   - canonical formatting drift (format/LML-F01), when check_format is set
    class Linter
      FORMAT_CODE = "format/LML-F01"

      def self.diagnostics(input, path: nil, check_format: true)
        new(input, path: path, check_format: check_format).diagnostics
      end

      # The diagnostic for a non-canonical document, or an empty list
      # when the source already equals its canonical rendering.
      def self.format_diagnostic(document, source, path: nil)
        canonical = ::Lutaml::Formatter::Canonical.new(document).render
        return [] if canonical == source

        [Diagnostic.build(
          FORMAT_CODE,
          message: "document is not in canonical LML form",
          file: path,
          line: 1,
          column: 1,
          length: 1,
        )]
      end

      # Normalizes an error into a Diagnostic carrying the source path
      # and position the parser attached, when it attached one.
      def self.diagnostic_for(error, path)
        record = error.diagnostic
        return record if record&.file

        Diagnostic.build(
          record&.code || "parse/LML-001",
          message: record&.message || error.message.lines.first.to_s.strip,
          file: record&.file || path,
          line: record&.line,
          column: record&.column,
          length: record&.length,
        )
      end

      def initialize(input, path: nil, check_format: true)
        @input = Source.wrap(input)
        @path = path || @input.path
        @check_format = check_format
      end

      def diagnostics
        source = @input.read
        document = Pipeline.call(@input, resolve_includes: false)
        document.source_path = @path if @path
        format_records = @check_format ? self.class.format_diagnostic(document, source, path: @path) : []
        resolve_includes(document)
        Validator.diagnostics(document) + format_records
      rescue ::Lutaml::Lml::IncludeResolver::Error => e
        [include_diagnostic(e)]
      rescue ::Lutaml::Lml::Error => e
        [self.class.diagnostic_for(e, @path)]
      end

      private

      def resolve_includes(document)
        return if document.include_paths.empty?

        IncludeResolver.resolve(document)
      end

      def include_diagnostic(error)
        Diagnostic.build(
          "parse/LML-003",
          message: error.message.lines.first.to_s.strip,
          file: @path,
        )
      end
    end
  end
end
