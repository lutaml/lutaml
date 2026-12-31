# frozen_string_literal: true

require "rubygems/requirement"
require "rubygems/version"
require "lutaml/model"

module Lutaml
  module Lml
    # A directory of versioned LML packages pinned by an
    # `lml-registry.json` index:
    #
    #   {
    #     "lml_registry": 1,
    #     "packages": [
    #       { "name": "ceramics", "version": "1.0.0",
    #         "path": "ceramics-1.0.0", "digest": "sha256:..." }
    #     ]
    #   }
    #
    # Loading validates every entry against the package it names: the
    # manifest name/version must match the entry, and the manifest
    # digest must equal the digest the registry pinned. Resolution
    # accepts `name`, `name@1.2.3`, or `name ~> 1.0` requirements.
    class PackageRegistry
      INDEX_FILE = "lml-registry.json"
      SCHEMA_VERSION = 1

      # One package version pinned by the registry index.
      class PackageEntry < Lutaml::Model::Serializable
        attribute :name, :string
        attribute :version, :string
        attribute :path, :string
        attribute :digest, :string

        key_value do
          map "name", to: :name
          map "version", to: :version
          map "path", to: :path
          map "digest", to: :digest
        end
      end

      # The `lml-registry.json` index.
      class Index < Lutaml::Model::Serializable
        attribute :lml_registry, :integer, default: SCHEMA_VERSION
        attribute :packages, "Lutaml::Lml::PackageRegistry::PackageEntry",
                             collection: true, default: -> { [] }

        key_value do
          map "lml_registry", to: :lml_registry
          map "packages", to: :packages
        end
      end

      attr_reader :root, :packages

      def self.load(directory)
        root = File.expand_path(directory.to_s)
        unless File.directory?(root)
          raise ModelPackage::Error.new("registry directory not found: #{directory}",
                                   code: :missing_registry, path: directory)
        end

        index = read_index(root)
        packages = index.packages.map { |entry| load_entry(root, entry) }
        duplicate = packages.map { |package| [package.name, package.version] }
          .tally.find { |_, count| count > 1 }&.first
        if duplicate
          raise ModelPackage::Error.new(
            "registry lists #{duplicate.first}@#{duplicate.last} more than once",
            code: :duplicate_package, path: File.join(root, INDEX_FILE),
          )
        end

        new(root: root, packages: packages)
      end

      def initialize(root: nil, packages: [])
        @root = root
        @packages = packages
        @by_name = packages.group_by(&:name)
      end

      # Resolve `name`, `name@1.2.3`, or `name ~> 1.0` (any
      # Gem::Requirement) to the highest satisfying package.
      def resolve(requirement)
        text = requirement.to_s.strip
        raise ModelPackage::Error.new("empty package requirement",
                                 code: :invalid_requirement) if text.empty?

        name, constraint = parse_requirement(text)
        candidates = @by_name[name]
        if candidates.nil? || candidates.empty?
          raise ModelPackage::Error.new(
            "package #{name.inspect} is not in the registry (available: #{available_names})",
            code: :unknown_package,
          )
        end

        range = build_requirement(constraint)
        matches = candidates.select { |package| range.satisfied_by?(version(package)) }
        if matches.empty?
          raise ModelPackage::Error.new(
            "no version of #{name} satisfies #{constraint.inspect} (available: #{available_versions(candidates)})",
            code: :unresolvable_requirement,
          )
        end

        matches.max_by { |package| version(package) }
      end

      def names
        @packages.map(&:name).uniq.sort
      end

      private

      def parse_requirement(text)
        if text.include?(" ") || text.include?("\t")
          name, constraint = text.split(/\s+/, 2)
          [name, constraint.strip]
        elsif text.include?("@")
          name, version = text.split("@", 2)
          [name, "= #{version}"]
        else
          [text, ">= 0"]
        end
      end

      def build_requirement(constraint)
        Gem::Requirement.new(*constraint.split(",").map(&:strip))
      rescue Gem::Requirement::BadRequirementError, ArgumentError => e
        raise ModelPackage::Error.new("invalid version constraint #{constraint.inspect}: #{e.message}",
                                      code: :invalid_requirement)
      end

      def version(package)
        Gem::Version.new(package.version)
      end

      def available_names
        names.empty? ? "(none)" : names.join(", ")
      end

      def available_versions(candidates)
        candidates.map(&:version).sort_by { |text| Gem::Version.new(text) }.join(", ")
      end

      def self.read_index(root)
        path = File.join(root, INDEX_FILE)
        unless File.file?(path)
          raise ModelPackage::Error.new("registry index not found: #{path}",
                                   code: :invalid_registry, path: path)
        end

        index = Index.from_json(File.read(path, encoding: "UTF-8"))
        unless index.lml_registry == SCHEMA_VERSION
          raise ModelPackage::Error.new(
            "unsupported registry schema #{index.lml_registry.inspect} (expected #{SCHEMA_VERSION})",
            code: :unsupported_version, path: path,
          )
        end
        index
      rescue ModelPackage::Error
        raise
      rescue StandardError => e
        raise ModelPackage::Error.new("invalid registry index #{path}: #{e.message.lines.first.to_s.strip}",
                                 code: :invalid_registry, path: path)
      end

      def self.load_entry(root, entry)
        path = File.join(root, INDEX_FILE)
        unless entry.name.to_s.match?(ModelPackage::NAME_PATTERN)
          raise ModelPackage::Error.new("invalid package name #{entry.name.inspect} in registry",
                                   code: :invalid_registry, path: path)
        end
        unless entry.version.to_s.match?(ModelPackage::VERSION_PATTERN)
          raise ModelPackage::Error.new("invalid package version #{entry.version.inspect} in registry",
                                   code: :invalid_registry, path: path)
        end
        unless entry.digest.to_s.match?(ModelPackage::DIGEST_PATTERN)
          raise ModelPackage::Error.new("invalid package digest #{entry.digest.inspect} in registry",
                                   code: :invalid_registry, path: path)
        end

        package_root = safe_root(root, entry.path, path)
        package = ModelPackage.load(package_root, expected_digest: entry.digest)
        unless package.name == entry.name && package.version == entry.version
          raise ModelPackage::Error.new(
            "registry entry #{entry.name}@#{entry.version} points at " \
            "#{package.name}@#{package.version}",
            code: :checksum_mismatch, path: package.manifest_path,
          )
        end
        package
      end

      def self.safe_root(root, relative, index_path)
        location = relative.to_s
        bad = location.empty? || location.include?("\\") ||
          location.include?("\0") || location.start_with?("/") ||
          location.match?(/\A[A-Za-z]:/) ||
          location.split("/", -1).any? { |part| ["", ".", ".."].include?(part) }
        if bad
          raise ModelPackage::Error.new("unsafe registry path #{relative.inspect}",
                                   code: :unsafe_path, path: index_path)
        end

        candidate = File.expand_path(location, root)
        unless candidate.start_with?("#{root}#{File::SEPARATOR}")
          raise ModelPackage::Error.new("registry path escapes the registry: #{relative.inspect}",
                                   code: :unsafe_path, path: index_path)
        end
        candidate
      end

      private_class_method :read_index, :load_entry, :safe_root
    end
  end
end
