# frozen_string_literal: true

require "lutaml/vobject"

module Lutaml
  module Vcard
    autoload :Card, "lutaml/vcard/card"
    autoload :Name, "lutaml/vcard/name"
    autoload :Organization, "lutaml/vcard/organization"
    autoload :Address, "lutaml/vcard/address"
    autoload :Property, "lutaml/vcard/property"
  end
end
