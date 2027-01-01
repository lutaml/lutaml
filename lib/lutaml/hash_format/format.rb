# frozen_string_literal: true

# Internal Hash format implementation. Loaded from lib/lutaml/hash_format.rb
# (the public entrypoint) and from lib/lutaml/model.rb (so the model
# entrypoint triggers the registration side effects).
# No require_relative "model" here — keeps the require graph acyclic.

module Lutaml
  module HashFormat
    class Error < StandardError; end

    autoload :Adapter, "#{__dir__}/adapter"
    autoload :Type, "#{__dir__}/type"
  end
end

lazy = Lutaml::Model::FormatRegistry.method(:lazy_constant)
Lutaml::Model::FormatRegistry.register(
  :hash,
  mapping_class: lazy.call("Lutaml::HashFormat::Adapter::Mapping"),
  adapter_class: lazy.call("Lutaml::HashFormat::Adapter::StandardAdapter"),
  transformer: lazy.call("Lutaml::HashFormat::Adapter::Transform"),
  key_value: true,
  adapter_options: {
    available: %i[standard standard_hash],
    default: :standard,
  },
)

Lutaml::Model::Type::Value.register_lazy_format_type_serializers(
  :hash,
  "Lutaml::HashFormat::Type::Serializers",
)
