# frozen_string_literal: true

module Lutaml
  module Model
    class DeltaUnsupportedError < Error
      attr_reader :format, :clause

      def initialize(format, clause = :incremental_projection_unsupported)
        @format = format
        @clause = clause
        super(
          "incremental projection (delta put) is not supported for " \
          "format :#{format} (opt-out clause: #{clause})",
        )
      end
    end
  end
end
