# frozen_string_literal: true

require "digest"
require "json"
require "lutaml/model"

module Lutaml
  module Lml
    # A reusable LML model package: a directory holding an
    # `lml-package.json` manifest and the `.lml`/`.lutaml` files it
    # lists. Every file is pinned by its SHA-256; the manifest's
    # `digest` pins the sorted (path, sha256) set:
    #
    #   sha256:<hex of "path\0sha256\n" sorted by path>
    #
    # Loading verifies the schema version, the name/version/namespace
    # shapes, path safety, each file's bytes, and the manifest digest.
    # An expected digest supplied by a registry must also match, which
    # pins the package identity out of band.
    class ModelPackage
      MANIFEST_FILE = "lml-package.json"
      SCHEMA_VERSION = 1

      NAME_PATTERN = /\A[a-z0-9][a-z0-9._-]*\z/
      NAMESPACE_PATTERN =
        /\A[A-Za-z_][A-Za-z0-9_]*(?:(?:::|\.)[A-Za-z_][A-Za-z0-9_]*)*\z/
      VERSION_PATTERN = /\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/
      DIGEST_PATTERN = /\Asha256:[0-9a-f]{64}\z/
      INVALID_PATH_PARTS = ["", ".", ".."].freeze

      # A package or registry validation failure. +code+ is a stable
      # symbol naming the failed check.
      class Error < ::Lutaml::Lml::Error
        attr_reader :code, :path

        def initialize(message, code: :invalid_package, path: nil)
          @code = code
          @path = path
          super(message)
        end
      end

      # One manifest file record: a relative path and its byte digest.
      class FileEntry < Lutaml::Model::Serializable
        attribute :path, :string
        attribute :sha256, :string

        key_value do
          map "path", to: :path
          map "sha256", to: :sha256
        end
      end

      # The `lml-package.json` manifest.
      class Manifest < Lutaml::Model::Serializable
        attribute :lml_package, :integer, default: SCHEMA_VERSION
        attribute :name, :string
        attribute :version, :string
        attribute :namespace, :string
        attribute :entry, :string
        attribute :digest, :string
        attribute :files, "Lutaml::Lml::ModelPackage::FileEntry", collection: true, default: -> { [] }

        key_value do
          map "lml_package", to: :lml_package
          map "name", to: :name
          map "version", to: :version
          map "namespace", to: :namespace
          map "entry", to: :entry
          map "digest", to: :digest
          map "files", to: :files
        end
      end

      attr_reader :root, :manifest

      %i[name version namespace entry digest files].each do |field|
        define_method(field) { @manifest.public_send(field) }
      end

      def self.digest_for(files)
        content = files
          .map { |file| [file.path.to_s, file.sha256.to_s] }
          .sort_by(&:first)
          .map { |path, sha| "#{path}\0#{sha}\n" }
          .join
        "sha256:#{Digest::SHA256.hexdigest(content)}"
      end

      def self.load(directory, expected_digest: nil)
        root = File.expand_path(directory.to_s)
        unless File.directory?(root)
          raise Error.new("package directory not found: #{directory}",
                          code: :missing_package, path: directory)
        end

        manifest = read_manifest(root)
        validate_manifest!(manifest, root, expected_digest)
        verify_files!(manifest, root)
        new(root: root, manifest: manifest)
      end

      # Build `lml-package.json` for the `.lml`/`.lutaml` files in
      # +directory+ and return the verified package.
      def self.pack(directory, name:, version:, namespace:, entry: nil,
                    force: false)
        root = File.expand_path(directory.to_s)
        unless File.directory?(root)
          raise Error.new("package directory not found: #{directory}",
                          code: :missing_package, path: directory)
        end

        manifest_path = File.join(root, MANIFEST_FILE)
        if File.exist?(manifest_path) && !force
          raise Error.new(
            "manifest already exists: #{manifest_path} (pass --force to overwrite)",
            code: :already_exists, path: manifest_path,
          )
        end

        relative_files = Dir.glob("**/*.{lml,lutaml}", base: root).sort
        if relative_files.empty?
          raise Error.new("no .lml or .lutaml files found in #{directory}",
                          code: :empty_package, path: directory)
        end

        entry = normalize_entry(entry, relative_files, directory)
        entries = relative_files.map do |relative|
          FileEntry.new(path: relative, sha256: file_digest(File.join(root, relative)))
        end
        manifest = Manifest.new(
          lml_package: SCHEMA_VERSION,
          name: name,
          version: version,
          namespace: namespace,
          entry: entry,
          digest: digest_for(entries),
          files: entries,
        )
        validate_manifest!(manifest, root, nil)
        File.write(manifest_path, "#{JSON.pretty_generate(manifest.to_hash)}\n")
        new(root: root, manifest: manifest)
      end

      def initialize(root:, manifest:)
        @root = root
        @manifest = manifest
      end

      def source_path
        File.join(root, manifest.entry.to_s)
      end

      # The package's entry LML source, read after verification.
      def source
        File.read(source_path, encoding: "UTF-8")
      end

      def manifest_path
        File.join(root, MANIFEST_FILE)
      end

      def file_paths
        manifest.files.map(&:path)
      end

      def self.read_manifest(root)
        path = File.join(root, MANIFEST_FILE)
        unless File.file?(path)
          raise Error.new("package manifest not found: #{path}",
                          code: :invalid_manifest, path: path)
        end

        Manifest.from_json(File.read(path, encoding: "UTF-8"))
      rescue Error
        raise
      rescue StandardError => e
        raise Error.new("invalid package manifest #{path}: #{e.message.lines.first.to_s.strip}",
                        code: :invalid_manifest, path: path)
      end

      def self.validate_manifest!(manifest, root, expected_digest)
        path = File.join(root, MANIFEST_FILE)
        unless manifest.lml_package == SCHEMA_VERSION
          raise Error.new(
            "unsupported package schema #{manifest.lml_package.inspect} (expected #{SCHEMA_VERSION})",
            code: :unsupported_version, path: path,
          )
        end
        unless manifest.name.to_s.match?(NAME_PATTERN)
          raise Error.new("invalid package name #{manifest.name.inspect}",
                          code: :invalid_manifest, path: path)
        end
        unless manifest.version.to_s.match?(VERSION_PATTERN)
          raise Error.new("invalid package version #{manifest.version.inspect} (expected MAJOR.MINOR.PATCH)",
                          code: :invalid_manifest, path: path)
        end
        unless manifest.namespace.to_s.match?(NAMESPACE_PATTERN)
          raise Error.new("invalid package namespace #{manifest.namespace.inspect}",
                          code: :invalid_manifest, path: path)
        end
        unless manifest.digest.to_s.match?(DIGEST_PATTERN)
          raise Error.new("invalid package digest #{manifest.digest.inspect}",
                          code: :invalid_manifest, path: path)
        end
        validate_file_entries!(manifest, root)
        validate_entry!(manifest, root)
        validate_digest!(manifest, root, expected_digest)
      end

      def self.validate_file_entries!(manifest, root)
        path = File.join(root, MANIFEST_FILE)
        entries = manifest.files.to_a
        if entries.empty?
          raise Error.new("package manifest lists no files", code: :invalid_manifest, path: path)
        end

        names = entries.map(&:path)
        duplicate = names.tally.find { |_, count| count > 1 }&.first
        if duplicate
          raise Error.new("duplicate package file #{duplicate.inspect}",
                          code: :invalid_manifest, path: path)
        end

        entries.each do |entry|
          unless entry.sha256.to_s.match?(DIGEST_PATTERN)
            raise Error.new("invalid file digest for #{entry.path.inspect}",
                            code: :invalid_manifest, path: path)
          end
          safe_path!(root, entry.path)
        end
      end

      def self.validate_entry!(manifest, root)
        path = File.join(root, MANIFEST_FILE)
        entry = manifest.entry.to_s
        unless manifest.files.any? { |file| file.path == entry }
          raise Error.new("package entry #{entry.inspect} is not listed in files",
                          code: :invalid_manifest, path: path)
        end
      end

      def self.validate_digest!(manifest, root, expected_digest)
        path = File.join(root, MANIFEST_FILE)
        actual = digest_for(manifest.files)
        unless actual == manifest.digest
          raise Error.new(
            "package digest mismatch: manifest declares #{manifest.digest}, files hash to #{actual}",
            code: :checksum_mismatch, path: path,
          )
        end
        return unless expected_digest

        unless expected_digest.to_s.match?(DIGEST_PATTERN)
          raise Error.new("invalid expected digest #{expected_digest.inspect}",
                          code: :checksum_mismatch, path: path)
        end
        return if expected_digest == manifest.digest

        raise Error.new(
          "registry pins #{manifest.name}@#{manifest.version} at #{expected_digest}, manifest is #{manifest.digest}",
          code: :checksum_mismatch, path: path,
        )
      end

      def self.verify_files!(manifest, root)
        manifest.files.each do |entry|
          file = safe_path!(root, entry.path)
          unless File.file?(file)
            raise Error.new("package file missing: #{entry.path}",
                            code: :missing_file, path: file)
          end

          actual = file_digest(file)
          next if actual == entry.sha256

          raise Error.new(
            "file digest mismatch for #{entry.path}: manifest declares #{entry.sha256}, file hashes to #{actual}",
            code: :checksum_mismatch, path: file,
          )
        end
      end

      def self.safe_path!(root, relative)
        location = relative.to_s
        bad = location.empty? || location.include?("\\") ||
          location.include?("\0") || location.start_with?("/") ||
          location.match?(/\A[A-Za-z]:/) ||
          location.split("/", -1).any? { |part| INVALID_PATH_PARTS.include?(part) }
        if bad
          raise Error.new("unsafe package path #{relative.inspect}",
                          code: :unsafe_path, path: File.join(root, location))
        end

        candidate = File.expand_path(location, root)
        real_root = File.realpath(root)
        unless candidate.start_with?("#{root}#{File::SEPARATOR}")
          raise Error.new("package path escapes the package: #{relative.inspect}",
                          code: :unsafe_path, path: candidate)
        end
        resolve_real_path(candidate, real_root, relative)
      end

      def self.resolve_real_path(candidate, real_root, relative)
        real = File.realpath(candidate)
        return real if real.start_with?("#{real_root}#{File::SEPARATOR}")

        raise Error.new("package path escapes the package: #{relative.inspect}",
                        code: :unsafe_path, path: candidate)
      rescue Errno::ENOENT
        candidate
      end

      def self.file_digest(path)
        "sha256:#{Digest::SHA256.file(path).hexdigest}"
      end

      def self.normalize_entry(entry, relative_files, directory)
        return relative_files.first if entry.nil? && relative_files.length == 1

        if entry.nil?
          raise Error.new(
            "package has #{relative_files.length} files; pass --entry to name the entry file",
            code: :invalid_manifest, path: directory,
          )
        end

        normalized = entry.to_s.delete_prefix("./")
        unless relative_files.include?(normalized)
          raise Error.new("entry #{entry.inspect} is not a package file",
                          code: :invalid_manifest, path: directory)
        end
        normalized
      end

      private_class_method :read_manifest, :validate_manifest!,
                           :validate_file_entries!, :validate_entry!,
                           :validate_digest!, :verify_files!,
                           :resolve_real_path, :file_digest, :normalize_entry
    end
  end
end
