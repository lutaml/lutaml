# frozen_string_literal: true

module Lutaml
  module Vcard
    # A vCard 3.0 or 4.0 component.
    class Card < Lutaml::Model::Serializable
      attribute :version, :string
      attribute :fn, Property, collection: true
      attribute :n, Name, collection: true
      attribute :bday, Property, collection: true
      attribute :anniversary, Property, collection: true
      attribute :gender, :string
      attribute :lang, Property, collection: true
      attribute :org, Organization, collection: true
      attribute :adr, Address, collection: true
      attribute :tel, Property, collection: true
      attribute :email, Property, collection: true
      attribute :geo, Property, collection: true
      attribute :key, Property, collection: true
      attribute :tz, Property, collection: true
      attribute :url, Property, collection: true
      attribute :note, Property, collection: true
      attribute :photo, Property, collection: true
      attribute :x_ablabel, Property, collection: true
      attribute :x_label, Property, collection: true

      vobject do
        type :component
        component_root "VCARD"

        map_property "VERSION", to: :version
        map_property "FN", to: :fn
        map_property "N", to: :n, type: :structured
        map_property "BDAY", to: :bday
        map_property "ANNIVERSARY", to: :anniversary
        map_property "GENDER", to: :gender, type: :raw
        map_property "LANG", to: :lang
        map_property "ORG", to: :org, type: :structured
        map_property "ADR", to: :adr, type: :structured
        map_property "TEL", to: :tel, type: :raw
        map_property "EMAIL", to: :email
        map_property "GEO", to: :geo, type: :raw
        map_property "KEY", to: :key, type: :raw
        map_property "TZ", to: :tz
        map_property "URL", to: :url, type: :raw
        map_property "NOTE", to: :note
        map_property "PHOTO", to: :photo, type: :raw
        map_property "X-ABLABEL", to: :x_ablabel
        map_property "X-LABEL", to: :x_label
      end
    end
  end
end
