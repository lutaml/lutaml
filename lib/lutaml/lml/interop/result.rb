# frozen_string_literal: true

module Lutaml
  module Lml
    module Interop
      # The outcome of one conversion: the converted artifact text and
      # its fidelity report. `to_s` returns the artifact so callers can
      # treat an import result as LML source text directly.
      class Result
        attr_reader :output, :report, :direction, :source_format, :target_format

        def initialize(output:, report:, direction:, source_format:, target_format:)
          @output = output.to_s
          @report = report
          @direction = direction.to_s
          @source_format = source_format.to_s
          @target_format = target_format.to_s
          freeze
        end

        alias lml output

        def to_s
          output
        end

        def include?(value)
          output.include?(value)
        end

        def ==(other)
          other.is_a?(Result) && other.output == output &&
            other.report == report && other.direction == direction &&
            other.source_format == source_format &&
            other.target_format == target_format
        end
      end
    end
  end
end
