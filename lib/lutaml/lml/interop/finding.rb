# frozen_string_literal: true

require "lutaml/model"

module Lutaml
  module Lml
    module Interop
      # One fidelity record: a source construct, where it appeared, and
      # how it fared in the conversion.
      #
      # Dispositions:
      #   mapped     - carried across losslessly (1:1 or semantically equal)
      #   normalized - carried across after an explicit canonical rewrite
      #   lossy      - carried across with reduced semantics (reported)
      #   refused    - not representable; omitted from the output (reported)
      #   ignored    - known standard no-op (e.g. imports: linkml:types)
      class Finding < Lutaml::Model::Serializable
        attribute :construct, :string
        attribute :location, :string
        attribute :disposition, :string
        attribute :detail, :string

        key_value do
          map "construct", to: :construct
          map "location", to: :location
          map "disposition", to: :disposition
          map "detail", to: :detail
        end

        def to_s
          "#{location}: #{construct} [#{disposition}] #{detail}"
        end
      end
    end
  end
end
