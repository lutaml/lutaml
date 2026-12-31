# frozen_string_literal: true

require "set"

module Lutaml
  module Lml
    # Resolves the `require` directives of an LML document against a
    # PackageRegistry. A directive naming a `.lml`/`.lutaml` file (or a
    # path containing `/`) resolves relative to the requiring document;
    # anything else is a package requirement such as `ceramics`,
    # `ceramics@1.0.0`, or `ceramics ~> 1.0`.
    #
    # Package entry sources are parsed after checksum verification and
    # their declarations are spliced into the requiring document under
    # the same flat-namespace rules as `include`. Resolved packages are
    # returned alongside the document so callers can record exactly
    # which name, version, namespace, and digest entered the build.
    # Successful resolution consumes the `require` directives.
    class PackageResolver
      class Error < ::Lutaml::Lml::Error
        attr_reader :code

        def initialize(message, code: :package_resolution)
          @code = code
          super(message)
        end
      end

      Resolution = Struct.new(:document, :packages, keyword_init: true)

      LOCAL_SUFFIXES = %w[.lml .lutaml].freeze

      PACKAGE_COLLISION_TEMPLATE =
        "duplicate declaration %<name>s (required from package %<label>s); " \
        "packages resolve into a flat namespace"

      LOCAL_COLLISION_TEMPLATE =
        "duplicate declaration %<name>s (required from %<label>s); " \
        "requires resolve into a flat namespace"

      def initialize(registry:)
        @registry = registry
      end

      # @param source [String, IO, Document] LML source, a readable IO,
      #   or a parsed Document
      # @param path [String, nil] source path for resolving local
      #   requirements and includes when source is a String
      # @return [Resolution]
      def resolve(source, path: nil)
        document = build_document(source, path)
        state = { packages: {}, namespaces: {} }
        packages = []
        chain = [document.source_path].compact
        resolve_requires(document, base_dir(document), state, packages, chain)
        Resolution.new(document: document, packages: packages)
      end

      private

      def build_document(source, path)
        if source.is_a?(Document)
          document = source
        else
          document = Pipeline.call(source, resolve_includes: false)
        end
        document.source_path = File.expand_path(path) if path && !document.source_path
        IncludeResolver.resolve(document) unless document.include_paths.empty?
        document
      end

      def base_dir(document)
        document.source_path ? File.dirname(document.source_path) : Dir.pwd
      end

      def resolve_requires(document, base_dir, state, packages, chain)
        requirements = Array(document.requires).dup
        document.requires = []
        requirements.each do |requirement|
          text = requirement.to_s.strip
          next if text.empty?

          if local_require?(text)
            resolve_local(document, text, base_dir, state, packages, chain)
          else
            resolve_package(document, text, state, packages, chain)
          end
        end
      end

      def local_require?(text)
        text.include?("/") || LOCAL_SUFFIXES.any? { |suffix| text.end_with?(suffix) }
      end

      def resolve_local(document, requirement, base_dir, state, packages, chain)
        path = File.expand_path(requirement, base_dir)
        unless File.file?(path)
          raise Error.new(
            "cannot resolve require #{requirement.inspect}: file not found (#{path})",
            code: :missing_require,
          )
        end
        if chain.include?(path)
          raise Error.new("circular require detected: #{path}", code: :circular_require)
        end

        included = File.open(path, "r:UTF-8") { |file| Pipeline.call(file) }
        resolve_requires(included, File.dirname(path), state, packages, chain + [path])
        DeclarationSplicer.splice!(
          document, included, label: path,
          collision_template: LOCAL_COLLISION_TEMPLATE, error_class: Error,
        )
      end

      def resolve_package(document, requirement, state, packages, chain)
        package = @registry.resolve(requirement)
        key = "#{package.name}@#{package.version}"
        return if state[:packages].key?(key)
        if chain.include?(key)
          raise Error.new("circular require detected: #{key}", code: :circular_require)
        end

        namespace = package.namespace.to_s
        existing = state[:namespaces][namespace]
        if existing && existing != key
          raise Error.new(
            "namespace #{namespace.inspect} is provided by both #{existing} and #{key}",
            code: :namespace_conflict,
          )
        end
        state[:namespaces][namespace] = key

        entry = File.open(package.source_path, "r:UTF-8") { |file| Pipeline.call(file) }
        resolve_requires(entry, File.dirname(package.source_path), state, packages, chain + [key])
        DeclarationSplicer.splice!(
          document, entry, label: key,
          collision_template: PACKAGE_COLLISION_TEMPLATE, error_class: Error,
        )
        state[:packages][key] = package
        packages << package
      end
    end
  end
end
