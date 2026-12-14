# frozen_string_literal: true

require "lutaml/model"

module Lutaml
  module Lml
    module Types
      # The compile type of a `type reference:(Class.attr)` attribute
      # (#1629). The attribute keeps string values — a reference literal
      # (`ref:(path)` / the `{reference: "path"}` map the document graph
      # stores) unwraps to its path — so consumers read plain strings,
      # while the type itself stays introspectable as a reference
      # (`attribute.type <= Lutaml::Lml::Types::Reference`).
      class Reference < Lutaml::Model::Type::String
        def self.cast(value)
          if value.is_a?(LiteralValue)
            cast(value.value)
          elsif value.is_a?(::Hash)
            found = value[:reference] || value["reference"]
            found.nil? ? super : found.to_s
          else
            super
          end
        end
      end
    end
  end
end
