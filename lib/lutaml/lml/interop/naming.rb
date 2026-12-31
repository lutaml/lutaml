# frozen_string_literal: true

module Lutaml
  module Lml
    module Interop
      # Deterministic name normalization for each target's identifier
      # rules. Callers record a `normalized` finding whenever the
      # returned name differs from the source name.
      module Naming
        CONSTANT = /\A[A-Z][A-Za-z0-9_]*\z/
        WORD = /\A[A-Za-z0-9_]+\z/
        ATTRIBUTE = %r{\A[A-Za-z0-9_][A-Za-z0-9_+\-/]*\z}
        PYTHON = /\A[A-Za-z_][A-Za-z0-9_]*\z/

        module_function

        # Ruby constant / LML class, enum and type name.
        def constant_name(raw, fallback: "Model")
          name = raw.to_s
          return name if name.match?(CONSTANT)

          parts = name.split(/[^A-Za-z0-9]+/).reject(&:empty?)
          candidate = parts.map { |part| part[0].upcase + part[1..].to_s }.join
          candidate = fallback if candidate.empty?
          candidate = candidate.gsub(/[^A-Za-z0-9_]/, "_")
          candidate = "_#{candidate}" unless candidate.match?(/\A[A-Za-z]/)
          candidate[0].upcase + candidate[1..]
        end

        # LML `models <name>` identifier (the grammar's `word` token).
        def word_name(raw, fallback: "LmlModel")
          name = raw.to_s.gsub(/[^A-Za-z0-9_]/, "_")
          name = fallback if name.empty?
          name = "_#{name}" unless name.match?(/\A[A-Za-z_]/)
          name
        end

        # LML attribute name (the grammar's `namechar` token).
        def attribute_name(raw, fallback: "value")
          name = raw.to_s
          return name if name.match?(ATTRIBUTE)

          cleaned = name.gsub(%r{[^A-Za-z0-9_+\-/]}, "_")
          cleaned = fallback if cleaned.empty?
          cleaned = "_#{cleaned}" unless cleaned.match?(/\A[A-Za-z0-9_]/)
          cleaned
        end

        # Python identifier for generated Pydantic fields and members.
        def python_identifier(raw, fallback: "field")
          name = raw.to_s
          return name if name.match?(PYTHON)

          cleaned = name.gsub(/[^A-Za-z0-9_]/, "_")
          cleaned = fallback if cleaned.empty?
          cleaned = "_#{cleaned}" unless cleaned.match?(/\A[A-Za-z_]/)
          cleaned
        end

        # Append a numeric suffix until +name+ is not in +taken+.
        def unique_name(name, taken)
          return name unless taken.include?(name)

          index = 2
          index += 1 while taken.include?("#{name}_#{index}")
          "#{name}_#{index}"
        end
      end
    end
  end
end
