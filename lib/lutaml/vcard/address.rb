# frozen_string_literal: true

module Lutaml
  module Vcard
    class Address < Lutaml::Model::Serializable
      attribute :post_office_box, :string, collection: true
      attribute :extended, :string, collection: true
      attribute :street, :string, collection: true
      attribute :locality, :string, collection: true
      attribute :region, :string, collection: true
      attribute :postal_code, :string, collection: true
      attribute :country, :string, collection: true
      attribute :group, :string
      attribute :type, :string, collection: true
      attribute :pref, :integer
      attribute :value_type, :string
      attribute :label, :string

      vobject do
        type :property
        property_root "ADR"

        map_value to: :group, type: :property_group
        map_parameter "TYPE", to: :type
        map_parameter "PREF", to: :pref
        map_parameter "VALUE", to: :value_type
        map_parameter "LABEL", to: :label

        map_field_set count: 7, item_type: :list
        map_field 0, to: :post_office_box
        map_field 1, to: :extended
        map_field 2, to: :street
        map_field 3, to: :locality
        map_field 4, to: :region
        map_field 5, to: :postal_code
        map_field 6, to: :country
      end
    end
  end
end
