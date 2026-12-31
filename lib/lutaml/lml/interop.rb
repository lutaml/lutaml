# frozen_string_literal: true

module Lutaml
  module Lml
    # Shared machinery for the LinkML and Pydantic import/export bridges
    # (lutaml/lutaml#2104). Every bridge converts through one neutral
    # schema graph (Schema and its declaration types): LinkML and
    # Pydantic importers build it, the LML emitter renders it as LML
    # source, the LML reader builds it from a parsed LML document, and
    # the LinkML, Pydantic Python and JSON Schema exporters render it.
    #
    # Unsupported constructs are never dropped silently: each converter
    # records a Finding with a disposition (`mapped`, `normalized`,
    # `lossy`, `refused` or `ignored`) on the Report, and `strict: true`
    # raises UnsupportedConstructError when any `refused` or `lossy`
    # finding exists.
    module Interop
      class UnsupportedConstructError < Lutaml::Lml::Error
        attr_reader :report

        def initialize(message, report: nil)
          @report = report
          super(message)
        end
      end

      DISPOSITIONS = %w[mapped normalized lossy refused ignored].freeze
      BLOCKING_DISPOSITIONS = %w[refused lossy].freeze

      autoload :Finding, "#{__dir__}/interop/finding"
      autoload :Report, "#{__dir__}/interop/report"
      autoload :Result, "#{__dir__}/interop/result"
      autoload :Schema, "#{__dir__}/interop/schema"
      autoload :TypeDef, "#{__dir__}/interop/schema"
      autoload :EnumDef, "#{__dir__}/interop/schema"
      autoload :EnumValue, "#{__dir__}/interop/schema"
      autoload :ClassDef, "#{__dir__}/interop/schema"
      autoload :AttributeDef, "#{__dir__}/interop/schema"
      autoload :Naming, "#{__dir__}/interop/naming"
      autoload :LmlEmitter, "#{__dir__}/interop/lml_emitter"
      autoload :LmlReader, "#{__dir__}/interop/lml_reader"
      autoload :SourceResolver, "#{__dir__}/interop/source_resolver"

      module_function

      # Unwrap a LML literal wrapper to its plain Ruby value.
      def unwrap_literal(value)
        value = value.value while value.is_a?(Lutaml::Lml::LiteralValue)
        value
      end

      # Raise when +strict+ is set and the report records a construct
      # that could not be carried across (refused or lossy).
      def raise_if_strict!(report, strict)
        return unless strict

        blocking = report.findings.select do |finding|
          BLOCKING_DISPOSITIONS.include?(finding.disposition)
        end
        return if blocking.empty?

        summary = blocking.map do |finding|
          "#{finding.location}: #{finding.construct} (#{finding.disposition})"
        end.join("; ")
        raise UnsupportedConstructError.new(
          "conversion has #{blocking.length} non-lossless construct(s): #{summary}",
          report: report,
        )
      end
    end
  end
end
