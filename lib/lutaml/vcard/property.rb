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
      attribute :language, :string
      attribute :altid, :string
      attribute :pid, :string, collection: true
      attribute :transfer_encoding, :string
      attribute :media_type, :string
      attribute :calendar_scale, :string

      vobject do
        type :property

        map_value to: :value
        map_value to: :group, type: :property_group
        map_parameter "ENCODING", to: :transfer_encoding
        map_parameter "TYPE", to: :type, comma_list: true
        map_parameter "PREF", to: :pref
        map_parameter "VALUE", to: :value_type
        map_parameter "LABEL", to: :label
        map_parameter "LANGUAGE", to: :language
        map_parameter "ALTID", to: :altid
        map_parameter "PID", to: :pid
        map_parameter "MEDIATYPE", to: :media_type
        map_parameter "CALSCALE", to: :calendar_scale
      end
    end
  end
end
