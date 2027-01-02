# frozen_string_literal: true

# Internal JSON format implementation. Loaded from lib/lutaml/json.rb
# (the public entrypoint) and from lib/lutaml/model.rb (so the model
# entrypoint triggers the registration side effects).
# No require_relative "model" here — keeps the require graph acyclic.

require "lutaml/model/runtime_compatibility"
require_relative "../key_value/format"

module Lutaml
  module Json
    class Error < StandardError; end

    autoload :Adapter, "#{__dir__}/adapter"
    autoload :Schema, "#{__dir__}/schema"
    autoload :Type, "#{__dir__}/type"

    # Convenience aliases for common classes at the module level
    # Allows Lutaml::Json::Mapping to resolve to Lutaml::Json::Adapter::Mapping
    def self.const_missing(name)
      if Adapter.const_defined?(name, false)
        Adapter.const_get(name, false)
      else
        super
      end
    end

    # Detect the JSON adapter to prefer. The yeptris engine (libyeptris C11)
    # comes first whenever it answers a probe — the same preference the
    # AdapterResolver kv lane applies; the json gem and the legacy
    # oj/multi_json adapters are fallbacks.
    def self.detect_adapter
      return :yeptris if Adapter::YeptrisAdapter.available?
      return :oj if defined?(::Oj)
      return :multi_json if defined?(::MultiJson)
      return :standard if defined?(::JSON)

      nil
    end
  end
end

lazy = Lutaml::Model::FormatRegistry.method(:lazy_constant)
Lutaml::Model::FormatRegistry.register(
  :json,
  mapping_class: lazy.call("Lutaml::Json::Adapter::Mapping"),
  adapter_class: lazy.call("Lutaml::Json::Adapter::StandardAdapter"),
  transformer: lazy.call("Lutaml::Json::Adapter::Transform"),
  key_value: true,
  adapter_options: {
    available: %i[standard standard_json multi_json oj yeptris],
    default: :standard,
  },
)

Lutaml::Model::Type::Value.register_lazy_format_type_serializers(
  :json,
  "Lutaml::Json::Type::Serializers",
)
