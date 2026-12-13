# frozen_string_literal: true

module Lutaml
  module Vcard
    # A content line with parameters and an optional group prefix.
    class Property < Lutaml::Model::Serializable
      attribute :value, :string
      attribute :group, :string
      attribute :type, :string, collection: true
      attribute :pref, :integer
      attribute :value_type, :string
      attribute :label, :string

      vobject do
        type :property

        map_value to: :value
        map_value to: :group, type: :property_group
        map_parameter "TYPE", to: :type
        map_parameter "PREF", to: :pref
        map_parameter "VALUE", to: :value_type
        map_parameter "LABEL", to: :label
      end
    end
  end
end
