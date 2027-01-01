# frozen_string_literal: true

# Internal YAML format implementation. Loaded from lib/lutaml/yaml.rb
# (the public entrypoint) and from lib/lutaml/model.rb (so the model
# entrypoint triggers the registration side effects).
# No require_relative "model" here — keeps the require graph acyclic.

module Lutaml
  module Yaml
    class Error < StandardError; end

    autoload :Adapter, "#{__dir__}/adapter"
    autoload :Schema, "#{__dir__}/schema"
    autoload :Type, "#{__dir__}/type"
  end
end

lazy = Lutaml::Model::FormatRegistry.method(:lazy_constant)
Lutaml::Model::FormatRegistry.register(
  :yaml,
  mapping_class: lazy.call("Lutaml::Yaml::Adapter::Mapping"),
  adapter_class: lazy.call("Lutaml::Yaml::Adapter::StandardAdapter"),
  transformer: lazy.call("Lutaml::Yaml::Adapter::Transform"),
  key_value: true,
  adapter_options: {
    available: %i[standard standard_yaml yeptris],
    default: :standard,
  },
  stream_methods: true,
)

Lutaml::Model::Type::Value.register_lazy_format_type_serializers(
  :yaml,
  "Lutaml::Yaml::Type::Serializers",
)
