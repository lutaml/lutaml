# frozen_string_literal: true

module Lutaml
  module Model
    # Mixin carrying the first-class Complement accessor. Serialize
    # instances get the accessor through Serialize itself; plain
    # (non-Serialize) model classes used with the XML `model` macro and
    # instance extensions include this module so the complement contract
    # holds on every parsed model.
    module Complementable
      attr_accessor :complement
    end
  end
end
