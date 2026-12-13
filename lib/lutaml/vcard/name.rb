# frozen_string_literal: true

module Lutaml
  module Vcard
    class Name < Lutaml::Model::Serializable
      attribute :family, :string, collection: true
      attribute :given, :string, collection: true
      attribute :additional, :string, collection: true
      attribute :prefix, :string, collection: true
      attribute :suffix, :string, collection: true
      attribute :group, :string
      attribute :sort_as, :string
      attribute :altid, :string
      attribute :language, :string

      vobject do
        type :property
        property_root "N"

        map_value to: :group, type: :property_group
        map_parameter "SORT-AS", to: :sort_as
        map_parameter "ALTID", to: :altid
        map_parameter "LANGUAGE", to: :language

        map_field_set count: 5, item_type: :list
        map_field 0, to: :family
        map_field 1, to: :given
        map_field 2, to: :additional
        map_field 3, to: :prefix
        map_field 4, to: :suffix
      end
    end
  end
end
