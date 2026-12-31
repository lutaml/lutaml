# frozen_string_literal: true

require "lutaml/model"

module Lutaml
  module Lml
    module Interop
      # Machine-readable fidelity report for one conversion. Serializes
      # through lutaml-model's declared key_value mapping (JSON and
      # YAML) so the report format is part of the same data model as
      # the rest of LutaML.
      class Report < Lutaml::Model::Serializable
        attribute :direction, :string
        attribute :source_format, :string
        attribute :target_format, :string
        attribute :findings, Finding, collection: true, default: -> { [] }

        key_value do
          map "direction", to: :direction
          map "source_format", to: :source_format
          map "target_format", to: :target_format
          map "findings", to: :findings
        end

        def add(construct:, location:, disposition:, detail: nil)
          findings << Finding.new(
            construct: construct.to_s,
            location: location.to_s,
            disposition: disposition.to_s,
            detail: detail&.to_s,
          )
          self
        end

        def refused
          findings.select { |finding| finding.disposition == "refused" }
        end

        def lossy
          findings.select { |finding| finding.disposition == "lossy" }
        end

        def normalized
          findings.select { |finding| finding.disposition == "normalized" }
        end

        def ignored
          findings.select { |finding| finding.disposition == "ignored" }
        end

        def refused?
          !refused.empty?
        end

        def lossless?
          refused.empty? && lossy.empty?
        end

        def summary
          findings.group_by(&:disposition).transform_values(&:length)
        end
      end
    end
  end
end
