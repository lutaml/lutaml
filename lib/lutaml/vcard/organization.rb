# frozen_string_literal: true

module Lutaml
  module Vcard
    # The organization name followed by any number of organizational units.
    class Organization < Lutaml::Model::Serializable
      attribute :components, :string, collection: true
      attribute :group, :string
      attribute :type, :string, collection: true
      attribute :pref, :integer
      attribute :value_type, :string
      attribute :label, :string
      attribute :altid, :string
      attribute :language, :string
      attribute :sort_as, :string

      vobject do
        type :property
        property_root "ORG"

        map_value to: :components, type: :structured_fields
        map_value to: :group, type: :property_group
        map_parameter "TYPE", to: :type, comma_list: true
        map_parameter "PREF", to: :pref
        map_parameter "VALUE", to: :value_type
        map_parameter "LABEL", to: :label
        map_parameter "ALTID", to: :altid
        map_parameter "LANGUAGE", to: :language
        map_parameter "SORT-AS", to: :sort_as
      end
    end
  end
end
