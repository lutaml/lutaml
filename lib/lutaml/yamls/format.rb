# frozen_string_literal: true

# Internal YAMLS format implementation. Loaded from lib/lutaml/yamls.rb
# (the public entrypoint) and from lib/lutaml/model.rb (so the model
# entrypoint triggers the registration side effects).
# No require_relative "model" here — keeps the require graph acyclic.

module Lutaml
  module Yamls
    class Error < StandardError; end

    autoload :Adapter, "#{__dir__}/adapter"
    autoload :AdapterLoader, "#{__dir__}/adapter_loader"
  end
end

lazy = Lutaml::Model::FormatRegistry.method(:lazy_constant)
Lutaml::Model::FormatRegistry.register(
  :yamls,
  mapping_class: lazy.call("Lutaml::Yamls::Adapter::Mapping"),
  adapter_class: lazy.call("Lutaml::Yamls::Adapter::StandardAdapter"),
  transformer: lazy.call("Lutaml::Yamls::Adapter::Transform"),
  key_value: true,
  adapter_loader: lazy.call("Lutaml::Yamls::AdapterLoader"),
  adapter_options: {
    available: %i[standard yeptris],
    default: :standard,
  },
)
