# frozen_string_literal: true

module Lutaml
  module Lml
    # Resolves `include <path>` directives on the parsed document tree
    # (lutaml/lutaml#1482): each included file is parsed through the
    # same pipeline and its declarations are spliced into the including
    # document BEFORE the canonical form — the semantic-includes
    # contract of rung 6 (lutaml/lutaml#1439): the checksum covers the
    # resolved document, so reorganizing files is a pure refactor. A
    # flat namespace with collision errors (never a silent override);
    # cycles rejected at resolve time.
    class IncludeResolver
      class Error < ::Lutaml::Lml::Error; end

      COLLISION_TEMPLATE =
        "duplicate declaration %<name>s (included from %<label>s); " \
        "includes resolve into a flat namespace"

      class << self
        def resolve(document, chain: [])
          new(document, chain: chain).resolve
        end
      end

      def initialize(document, chain: [])
        @document = document
        @chain = chain
      end

      def resolve
        @document.include_paths.each do |declared_path|
          splice(resolve_path(declared_path))
        end
        @document.include_paths.clear
        @document
      end

      private

      def resolve_path(declared_path)
        base_dir = @document.source_path ? File.dirname(@document.source_path) : Dir.pwd
        File.expand_path(declared_path, base_dir)
      end

      def splice(path)
        if @chain.include?(path)
          raise Error,
                "circular include detected: #{path}"
        end

        included = parse_included(path)
        DeclarationSplicer.splice!(
          @document, included,
          label: path,
          collision_template: COLLISION_TEMPLATE,
          error_class: Error
        )
      end

      def parse_included(path)
        File.open(path, "r:UTF-8") do |file|
          Pipeline.call(Source.new(file), chain: @chain + [path])
        end
      rescue SystemCallError => e
        raise Error, "cannot read include #{path}: #{e.message}"
      end
    end
  end
end
