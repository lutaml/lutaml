# frozen_string_literal: true

module Lutaml
  module Contract
    # OpenAPI 3.1 document export: the model graph as
    # components.schemas (JSON Schema 2020-12 dialect), with $refs
    # rewritten to the component location and the contract identity in a
    # root x-lutaml-contract extension.
    module Openapi
      VERSION = "3.1.0"

      module_function

      def export(roots, profile: :permissive, encoding: :ruby_native,
                 title: nil, version: "1.0.0", description: nil, root: nil,
                 register: nil)
        classes = Source.roots(roots, root: root)
        prof = Profile.fetch(profile, encoding)
        identity = Identity.build(classes, profile: prof, register: register)
        {
          "openapi" => VERSION,
          "info" => info(classes, title, version, description),
          "paths" => {},
          "components" => {
            "schemas" => Components.build(classes, profile: prof, register: register),
          },
          "x-lutaml-contract" => identity.to_annotation,
        }
      end

      def info(classes, title, version, description)
        {
          "title" => title || classes.first.name.split("::").last,
          "version" => version,
          "description" => description || classes.first.desc,
        }.compact
      end
    end
  end
end
