# frozen_string_literal: true

module Lutaml
  module Contract
    # Resolves model declarations into root classes and the LML bundle
    # that pins contract identity, and materializes a bundle transiently
    # for bundle-side validation.
    module Source
      module_function

      # @param input [Class, Array<Class>, Lutaml::Lml::LoadedModel]
      # @param root [String, Symbol, nil] explicit LML root name
      # @return [Array<Class>]
      def roots(input, root: nil)
        case input
        when ::Class
          raise ArgumentError, "unknown root #{root.inspect} for a single class" if root

          [input]
        when ::Array
          raise ArgumentError, "unknown root #{root.inspect} for a class list" if root
          unless input.all?(::Class)
            raise ArgumentError, "expected model classes, got #{input.map(&:class).uniq.inspect}"
          end

          input
        else
          loaded_roots(input, root)
        end
      end

      def loaded_roots(input, root)
        unless defined?(::Lutaml::Lml::LoadedModel) &&
            input.is_a?(::Lutaml::Lml::LoadedModel)
          raise ArgumentError,
                "expected a model class, an array of model classes, or a " \
                "loaded LML model; got #{input.class}"
        end

        classes = input.classes
        return [fetch_loaded(classes, root)] if root

        candidates = top_level_candidates(classes)
        return [candidates.values.first] if candidates.size == 1
        return [classes.values.first] if classes.size == 1 && candidates.empty?

        names = (candidates.empty? ? classes.keys : candidates.keys).sort
        raise ArgumentError,
              "specify a root model; candidates: #{names.join(', ')}"
      end

      def fetch_loaded(classes, root)
        name = root.to_s
        classes[name] || classes[name.split("::").last] ||
          raise(ArgumentError,
                "unknown LML root #{root.inspect}; candidates: " \
                "#{classes.keys.sort.join(', ')}")
      end

      # Classes that no other loaded class references by attribute type,
      # mirroring LoadedModel's default schema root.
      def top_level_candidates(classes)
        referenced = classes.values.flat_map do |klass|
          klass.attributes.values.map(&:type)
        end
        classes.reject { |_, klass| referenced.include?(klass) }
      end

      # The resolved register for reading a class's attributes.
      def register_for(klass, register)
        register&.to_sym || klass.lutaml_default_register ||
          Lutaml::Model::Config.default_register
      end

      # Materialize a validated bundle into a transient namespace for the
      # duration of the block and remove every installed constant
      # afterwards. Yields model ID => generated class.
      def with_materialized(bundle, type_bindings: {})
        holder_name = "LutamlContractMaterialized#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}"
        holder = Module.new
        Object.const_set(holder_name, holder)
        classes = Lutaml::Model::Lml.import_bundle(bundle, namespace: holder,
                                                           type_bindings: type_bindings)
        install_model_names(classes, bundle)
        yield classes
      ensure
        Object.send(:remove_const, holder_name) if holder_name && Object.const_defined?(holder_name, false)
      end

      # Materialized classes carry the transient namespace prefix; restore
      # each class's declared model name so declaration projections (and the
      # model fingerprint) match the source model.
      def install_model_names(classes, bundle)
        models = bundle.models
        classes.each do |id, klass|
          model_name = models.fetch(id).fetch("model")
          klass.define_singleton_method(:name) { model_name }
        end
      end
    end
  end
end
