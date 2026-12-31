# frozen_string_literal: true

module Lutaml
  module Contract
    # The outcome of importing a contract into LML: the LML model source,
    # the conversion report, the contract identity carried by the source
    # artifact (if any), and the helpers that compile the LML into model
    # classes and generated runtime code.
    class ImportResult
      attr_reader :format, :lml, :report, :identity, :models, :root_names

      def initialize(format:, lml:, report:, identity:, models:, root_names:)
        @format = format
        @lml = lml
        @report = report
        @identity = identity
        @models = models
        @root_names = root_names
        freeze
      end

      # Compile the LML source into a loaded model. With no namespace the
      # classes are anonymous (named after their LML class names without
      # installing constants).
      def loaded_model(namespace: nil)
        Lutaml::Lml.load(lml, namespace: namespace)
      end

      # Compiled model classes by LML name.
      def classes(namespace: nil)
        loaded_model(namespace: namespace).classes
      end

      # Generated Ruby model source files: a relative path => text map,
      # or absolute paths when +out_dir+ is given.
      def ruby_source(namespace:, out_dir: nil)
        Lutaml::Lml.generate_ruby(lml, namespace: namespace, out_dir: out_dir)
      end

      def to_h
        {
          "format" => format,
          "models" => models,
          "roots" => root_names,
          "identity" => identity,
          "report" => report.to_h,
          "lml" => lml,
        }.compact
      end

      def to_json(*)
        JSON.generate(to_h)
      end
    end
  end
end
