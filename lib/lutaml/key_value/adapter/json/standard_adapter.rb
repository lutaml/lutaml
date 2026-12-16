# frozen_string_literal: true

require "json"
require_relative "../../../json/generator_options"

# Backward compatibility - delegates to Lutaml::Json::Adapter
# @deprecated Use Lutaml::Json::Adapter::StandardAdapter instead

module Lutaml
  module KeyValue
    module Adapter
      module Json
        class StandardAdapter < Document
          FORMAT_SYMBOL = :json

          # Honours a caller-passed :max_nesting: the stdlib default caps
          # nesting at 100, where the yeptris engine parses without a cap,
          # so the LML importer asks for no cap and lets the validator own
          # the depth refusal identically on both engines (lutaml#1649).
          def self.parse(json, options = {})
            return JSON.parse(json) unless options.key?(:max_nesting)

            JSON.parse(json, max_nesting: options[:max_nesting])
          end

          # This adapter hands its payload to the stdlib generator, so a
          # JSON::State carrying the outer formatting is meaningful here.
          def accepts_generator_state?
            true
          end

          def to_json(*args)
            # Handle KeyValueElement input (new symmetric architecture)
            attributes_to_serialize = @attributes

            unless Lutaml::Json::GeneratorOptions.lutaml_options?(args.first)
              return JSON.generate(attributes_to_serialize, args.first)
            end

            options = args.first || {}
            generator_options = Lutaml::Json::GeneratorOptions.filter(options)

            if options[:pretty]
              JSON.pretty_generate(attributes_to_serialize, generator_options)
            else
              JSON.generate(attributes_to_serialize, generator_options)
            end
          end
        end
      end
    end
  end
end
