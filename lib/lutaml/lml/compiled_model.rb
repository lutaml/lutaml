# frozen_string_literal: true

module Lutaml
  module Lml
    # A loaded LML registry that also accepts a keyword root for YAML Schema.
    class CompiledModel < LoadedModel
      UNSPECIFIED_ROOT = Object.new.freeze
      private_constant :UNSPECIFIED_ROOT

      def to_yaml_schema(positional_root = UNSPECIFIED_ROOT,
                         root: UNSPECIFIED_ROOT, **options)
        if root.equal?(UNSPECIFIED_ROOT)
          root = positional_root.equal?(UNSPECIFIED_ROOT) ? nil : positional_root
        elsif !positional_root.equal?(UNSPECIFIED_ROOT)
          raise ArgumentError, "Specify the schema root either positionally or with root:"
        end

        super(root, **options)
      end
    end
  end
end
