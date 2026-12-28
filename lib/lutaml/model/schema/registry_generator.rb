# frozen_string_literal: true

module Lutaml
  module Model
    module Schema
      # Base class for per-format registry generators (one Ruby file that
      # declares autoloads + a `self.register_all` that registers every
      # generated class with the model registry).
      #
      # Subclasses customize the emitted pieces (e.g., XSD adds import
      # resolution phases to the registration body) but inherit the shared
      # module-wrap and autoload/registration emit methods.
      #
      # The skeleton is plain string interpolation (#generate): an ERB
      # compiler cannot be built in a worker Ractor — the ERB object held
      # in a constant was unshareable (lutaml/lutaml#1927), and building
      # one per call still reads ERB's unshareable `NOT_GIVEN` default
      # argument from a worker on the erb that ships with Ruby 3.4.
      class RegistryGenerator
        def self.generate(model_entries, options = {})
          new(model_entries, options).generate
        end

        # `model_entries` is an Array of CompiledOutput::Entry with kind
        # `:model`. `options[:namespaces]` is an Array of `:namespace`
        # entries, autoloaded but never registered.
        def initialize(model_entries, options)
          @classes = model_entries
          @namespaces = options[:namespaces] || []
          @module_namespace = options[:module_namespace]
          @register_id = options[:register_id] || :default
          @modules = @module_namespace&.split("::") || []
        end

        def generate
          return nil unless @module_namespace

          source = <<~RUBY
            # frozen_string_literal: true
            # Auto-generated central registry for #{@module_namespace}

            #{module_opening}#{autoload_declarations}

              def self.register_all
                context = Lutaml::Model::GlobalContext.context(:#{@register_id}) ||
                          Lutaml::Model::GlobalContext.create_context(id: :#{@register_id})

            #{registration_body}
              end
            #{module_closing}
          RUBY
          # The skeleton ends with the closing module line and no final
          # newline, the shape the ERB template's trailing trim produced.
          source.chomp
        end

        private

        # The body of `def self.register_all`. Default is just the
        # registration block; subclasses can override to add extra phases
        # (e.g., XSD's ensure_imports! / ensure_mappings_imported! passes).
        def registration_body
          registration_calls
        end

        # Inside-`register_all` indent, used by phase-comment overrides.
        def body_indent
          "  " * (module_depth + 1)
        end

        # Autoload every generated constant: model classes AND namespace
        # classes. Models are then registered with `register_all`;
        # namespaces are only autoloaded (model classes reference them
        # in their `namespace ...` mapping declarations).
        def autoload_declarations
          indent = "  " * module_depth
          module_subdir = @module_namespace.split("::").map(&:downcase).join("/")
          (@classes + @namespaces).map do |entry|
            class_name = Utils.camel_case(entry.name)
            file_name = Utils.snake_case(entry.name)
            "#{indent}autoload :#{class_name}, " \
              "File.join(__dir__, \"#{module_subdir}\", \"#{file_name}\")"
          end.join("\n")
        end

        def registration_calls
          indent = "  " * (module_depth + 1)
          @classes.map do |entry|
            class_name = Utils.camel_case(entry.name)
            id = Utils.snake_case(entry.name).to_sym
            "#{indent}#{class_name} # Trigger autoload\n" \
              "#{indent}context.registry.register(:#{id}, #{class_name})\n" \
              "#{indent}#{class_name}.set_register_context(:#{@register_id})"
          end.join("\n")
        end

        # Thin forwarders to the module wrap logic in
        # `Lutaml::Model::Schema::ModuleNesting`, named for the skeleton's
        # opening and closing lines.
        def module_opening
          ModuleNesting.opening(Array(@modules))
        end

        def module_closing
          ModuleNesting.closing(Array(@modules))
        end

        def module_depth
          @modules.size
        end
      end
    end
  end
end
