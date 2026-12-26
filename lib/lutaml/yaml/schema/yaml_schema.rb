# frozen_string_literal: true

require "yaml"

module Lutaml
  module Yaml
    module Schema
      # YAML Schema generator for Lutaml models
      #
      # Generates YAML Schema from Lutaml model classes.
      # Extends the shared BaseSchema infrastructure.
      class YamlSchema < Lutaml::Model::Schema::BaseSchema
        class << self
          include Lutaml::Model::Schema::SharedMethods

          def generate(
            klass,
            id: nil,
            title: nil,
            description: nil,
            pretty: false
          )
            options = {
              schema: "https://json-schema.org/draft/2020-12/schema",
              id: id,
              title: title,
              description: description,
              pretty: pretty,
            }

            super(klass, options)
          end

          def format_schema(schema, options)
            <<~SCHEMA
              %YAML 1.1
              #{options[:pretty] ? schema.to_yaml : YAML.dump(schema)}
            SCHEMA
          end

          # LML-compiled classes carry their declared cardinality
          # (lml_cardinality: { attr => [min, max] }). A lower bound >= 1
          # puts the attribute in the object's `required` list; a collection
          # gains minItems (min >= 1) and maxItems (finite max > 1).
          def generate_definitions(klasses)
            schema = super
            Lutaml::Model::Schema::Generator::DefinitionsCollection
              .from_classes(klasses).definitions.each do |definition|
                model = definition.type
                next unless model.respond_to?(:lml_cardinality)

                apply_cardinality(schema.fetch(definition.name),
                                  model.lml_cardinality)
              end
            schema
          end

          def generate_model_classes(schema)
            definitions = definition_collection_class.new(schema["$defs"])

            definitions.transform_values do |definition|
              generate_model_class(definition)
            end
          end

          private

          def apply_cardinality(entry, cardinality)
            required = []
            cardinality.each do |attr_name, (min, max)|
              name = attr_name.to_s.gsub("::", "_")
              property = entry.fetch("properties")[name]
              next unless property

              required << name if min >= 1
              next unless property["type"] == "array"

              property["minItems"] = min if min >= 1
              property["maxItems"] = max if max.finite? && max > 1
            end
            entry["required"] = required if required.any?
          end

          def generate_model_class(schema)
            template = File.join(__dir__, "..", "..", "model", "schema",
                                 "templates", "model.erb")

            Lutaml::Model::Schema::Renderer.render(template, schema: schema)
          end

          def definition_collection_class
            Lutaml::Model::Schema::Decorators::DefinitionCollection
          end
        end
      end
    end
  end
end
