# frozen_string_literal: true

require "lutaml/model"

require "lutaml/lml/positioned"
require "lutaml/lml/diagnostic"

module Lutaml
  module Lml
    # An LML profile manifest: a versioned, namespaced vocabulary
    # declaration encoded as a canonical LML instance of
    # `<prefix>::Profile` carrying name, version, namespace, uri,
    # optional evaluator, and constructs (lutaml/docs LutaML Profile 1).
    #
    # Language-specific constructs (Primmel, Selagraph) are ordinary
    # canonical LML constructs declared by a profile model package and
    # gated by a profile requirement (`require "<name>/<version>"`).
    # Profiles are data: a document can be parsed, validated, canonically
    # re-emitted, and transferred without executing the profile's
    # semantics.
    class Profile < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # Reserved namespace table (LutaML Profile 1).
      RESERVED_NAMESPACES = {
        "primmel" => {
          "prefix" => "primmel",
          "uri" => "urn:primmel:vocab:",
          "profile" => "primmel",
        },
        "selm" => {
          "prefix" => "selm",
          "uri" => "https://www.selagraph.org/ns/selm#",
          "profile" => "selagraph",
        },
      }.freeze

      # Profile name -> namespace prefix for the reserved profiles.
      PROFILE_NAMESPACES = {
        "primmel" => "primmel",
        "selagraph" => "selm",
      }.freeze

      REQUIRED_FIELDS = %w[name version namespace uri constructs].freeze
      CONTRACT_FIELDS = %w[name version namespace uri evaluator constructs].freeze

      NAME_PATTERN = /\A[a-z][a-z0-9-]*\z/
      VERSION_PATTERN = /\A[0-9]+(?:\.[0-9]+)+\z/
      EVALUATOR_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
      NAMESPACE_PATTERN = /\A[A-Za-z][A-Za-z0-9_-]*\z/
      URI_PATTERN = /\A[A-Za-z][A-Za-z0-9+.-]*:\S+\z/
      CONSTRUCT_PATTERN = /\A([a-z][a-z0-9-]*)::([A-Za-z0-9_]+)\z/

      # A malformed manifest, a conflicting registry entry, or an invalid
      # profile requirement. Carries the structured diagnostic when one
      # could be built.
      class Error < ::Lutaml::Lml::Error
        attr_reader :code

        def initialize(message, code: :profile, diagnostic: nil)
          @code = code
          super(message, diagnostic: diagnostic)
        end
      end

      attribute :name, :string
      attribute :version, :string
      attribute :namespace, :string
      attribute :uri, :string
      attribute :evaluator, :string
      attribute :constructs, :string, collection: true, default: -> { [] }

      key_value do
        map "name", to: :name
        map "version", to: :version
        map "namespace", to: :namespace
        map "uri", to: :uri
        map "evaluator", to: :evaluator
        map "constructs", to: :constructs
      end

      class << self
        # The canonical manifest record of a document.
        def manifest_for(document, require_manifest: false, allow_invalid: false)
          diagnostics = diagnostics_for(document, require_manifest: require_manifest)
          instances = manifest_instances(document)
          if instances.empty?
            raise_manifest_error(diagnostics, "no profile manifest instance") if require_manifest

            return nil
          end
          profile = build_profile(instances.first, document)
          if !allow_invalid && diagnostics.any? { |d| d.severity == "error" }
            raise_manifest_error(diagnostics)
          end
          profile
        end

        # Every manifest instance declared by the document, in source order.
        def manifests_for(document, allow_invalid: false)
          instances = manifest_instances(document)
          return [] if instances.empty?

          diagnostics = diagnostics_for(document)
          if !allow_invalid && diagnostics.any? { |d| d.severity == "error" }
            raise_manifest_error(diagnostics)
          end
          instances.map { |instance| build_profile(instance, document) }
        end

        # Parse a canonical LML profile manifest from source text, a file
        # path, an IO, a Document, a Hash, or another Profile.
        def coerce(input, require_manifest: true, allow_invalid: false)
          return input if input.is_a?(Profile)
          if input.is_a?(Hash)
            return Profile.from_hash(input.transform_keys(&:to_s))
          end

          document =
            if input.is_a?(Document)
              input
            else
              parse_manifest_document(input)
            end
          manifest_for(document,
                       require_manifest: require_manifest,
                       allow_invalid: allow_invalid)
        end

        alias from_document manifest_for
        alias from_lml coerce

        # Structured LutaML Profile 1 diagnostics for the manifest
        # instances in a document. When +require_manifest+ is true, a
        # document with no manifest instance is itself an
        # `LML-PROF-MANIFEST-INVALID` error.
        def diagnostics_for(document, require_manifest: false)
          instances = manifest_instances(document)
          if instances.empty?
            return [] unless require_manifest

            return [diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "no <prefix>::Profile profile manifest instance is declared",
              document: document,
              position: document.source_position,
            )]
          end

          diagnostics = instances.flat_map { |instance| instance_diagnostics(instance, document) }
          diagnostics.concat(duplicate_manifest_diagnostics(instances, document))
          diagnostics
        end

        # Validate a free-standing Profile record (registry registration
        # and capability declaration).
        def value_diagnostics(profile)
          diagnostics = []
          name = profile.name.to_s
          version = profile.version.to_s
          namespace = profile.namespace.to_s
          uri = profile.uri.to_s
          evaluator = profile.evaluator.to_s

          if name.empty? || !NAME_PATTERN.match?(name)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest name '#{name}' is not a lower-case profile name",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          end
          if version.empty? || !VERSION_PATTERN.match?(version)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest version '#{version}' is not a dotted numeric version",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          end
          if namespace.empty? || !NAMESPACE_PATTERN.match?(namespace)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest namespace '#{namespace}' is not a valid namespace prefix",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          end
          if uri.empty? || !URI_PATTERN.match?(uri)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest uri '#{uri}' is not an absolute URI",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          end
          diagnostics.concat(reserved_namespace_diagnostics(namespace, uri, profile: name, version: version))
          if !evaluator.empty? && !EVALUATOR_PATTERN.match?(evaluator)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest evaluator '#{evaluator}' is not a valid evaluator identifier",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          end
          constructs = Array(profile.constructs)
          if constructs.empty?
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest constructs must be a non-empty list",
              profile: name, version: version, namespace: namespace, uri: uri,
            )
          else
            if constructs.map(&:to_s) != constructs.map(&:to_s).sort
              diagnostics << diagnostic(
                "LML-PROF-MANIFEST-INVALID",
                "profile manifest constructs are not sorted ascending",
                profile: name, version: version, namespace: namespace, uri: uri,
              )
            end
            if constructs.map(&:to_s).uniq.length != constructs.length
              diagnostics << diagnostic(
                "LML-PROF-MANIFEST-INVALID",
                "profile manifest constructs contain duplicates",
                profile: name, version: version, namespace: namespace, uri: uri,
              )
            end
            constructs.each do |construct|
              match = CONSTRUCT_PATTERN.match(construct.to_s)
              unless match
                diagnostics << diagnostic(
                  "LML-PROF-MANIFEST-INVALID",
                  "profile manifest construct '#{construct}' is not <prefix>::<Class>",
                  profile: name, version: version, namespace: namespace, uri: uri,
                )
                next
              end
              next if namespace.empty? || match[1] == namespace

              diagnostics << diagnostic(
                "LML-PROF-CONSTRUCT-UNKNOWN",
                "profile manifest construct '#{construct}' does not use namespace '#{namespace}'",
                profile: name, version: version, namespace: namespace, uri: uri,
              )
            end
          end
          diagnostics
        end

        # The manifest instances of a document whose type is
        # `<prefix>::Profile` (or the unqualified `Profile`).
        def manifest_instances(document)
          instances = []
          instances << document.instance if document.instance
          instances.concat(Array(document.instances&.instances))
          instances.select { |instance| manifest_type?(instance.type) }
        end

        def manifest?(document)
          !manifest_instances(document).empty?
        end

        def manifest_type?(type)
          text = type.to_s
          text == "Profile" || text.end_with?("::Profile")
        end

        # Class names declared by the profile model package for +prefix+.
        def model_package_classes(document, prefix)
          names = []
          if document.name.to_s == prefix
            names.concat(Array(document.classes).map { |klass| klass.name.to_s })
          end
          Array(document.classes).each do |klass|
            name = klass.name.to_s
            names << name.split("::", 2).last if name.start_with?("#{prefix}::")
          end
          Array(document.packages).each do |package|
            collect_package_classes(package, prefix, names)
          end
          names.uniq
        end

        private

        def collect_package_classes(package, prefix, names)
          package_name = package.name.to_s
          if package_name == prefix || package_name.start_with?("#{prefix}::")
            names.concat(Array(package.classes).map { |klass| klass.name.to_s })
          end
          Array(package.packages).each do |nested|
            collect_package_classes(nested, prefix, names)
          end
        end

        def parse_manifest_document(input)
          if input.is_a?(String) && File.file?(input)
            File.open(input, "r:UTF-8") { |file| Pipeline.call(file, resolve_includes: false) }
          else
            Pipeline.call(input, resolve_includes: false)
          end
        end

        def build_profile(instance, document)
          constructs_value = attribute_raw_value(instance, "constructs")
          profile = new(
            name: attribute_string(instance, "name"),
            version: attribute_string(instance, "version"),
            namespace: attribute_string(instance, "namespace"),
            uri: attribute_string(instance, "uri"),
            evaluator: attribute_optional_string(instance, "evaluator"),
            constructs: constructs_value.is_a?(Array) ? constructs_value.map(&:to_s) : [],
          )
          profile.source_path = document.source_path
          profile.source_position = instance.source_position
          profile
        end

        def instance_diagnostics(instance, document)
          diagnostics = []
          label = instance_label(instance)
          fields = Array(instance.attributes).each_with_object({}) do |attribute, map|
            next if attribute.name.to_s.empty?

            map[attribute.name.to_s] = attribute
          end
          name = attribute_string(instance, "name")
          version = attribute_string(instance, "version")
          namespace = attribute_string(instance, "namespace")
          uri = attribute_string(instance, "uri")
          evaluator = attribute_optional_string(instance, "evaluator")

          field_position = lambda do |field|
            fields[field]&.source_position || instance.source_position
          end

          # The manifest instance is a canonical LML instance of
          # `<prefix>::Profile`; its namespace prefix is the class prefix.
          type_prefix = instance.type.to_s[/(.+?)::Profile\z/, 1]
          if type_prefix.nil?
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} must be an instance of <prefix>::Profile",
              document: document,
              position: instance.source_position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          elsif !namespace.empty? && type_prefix != namespace
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} class prefix '#{type_prefix}' does not match namespace '#{namespace}'",
              document: document,
              position: instance.source_position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          # Required fields.
          REQUIRED_FIELDS.each do |field|
            attribute = fields[field]
            value =
              if field == "constructs"
                raw = attribute_raw_value(instance, "constructs")
                raw.is_a?(Array) && !raw.empty? ? "present" : ""
              else
                attribute_string(instance, field)
              end
            next unless value.empty? || attribute.nil?

            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} is missing required field '#{field}'",
              document: document,
              position: field_position.call(field),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          unless name.empty? || NAME_PATTERN.match?(name)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} name '#{name}' is not a lower-case profile name",
              document: document, position: field_position.call("name"),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          unless version.empty? || VERSION_PATTERN.match?(version)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} version '#{version}' is not a dotted numeric version",
              document: document, position: field_position.call("version"),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          unless namespace.empty? || NAMESPACE_PATTERN.match?(namespace)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} namespace '#{namespace}' is not a valid namespace prefix",
              document: document, position: field_position.call("namespace"),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          unless uri.empty? || URI_PATTERN.match?(uri)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} uri '#{uri}' is not an absolute URI",
              document: document, position: field_position.call("uri"),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          diagnostics.concat(reserved_namespace_diagnostics(
                               namespace, uri, document: document,
                                               position: field_position.call("uri"), profile: name, version: version
                             ))
          if !evaluator.to_s.empty? && !EVALUATOR_PATTERN.match?(evaluator)
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} evaluator '#{evaluator}' is not a valid evaluator identifier",
              document: document, position: field_position.call("evaluator"),
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          # Instance name equals the profile name.
          instance_name = instance.name.to_s
          if !name.empty? && !instance_name.empty? && instance_name != name
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} instance name must equal the profile name '#{name}'",
              document: document, position: instance.source_position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          # Canonical field order.
          present = CONTRACT_FIELDS.select { |field| fields.key?(field) }
          actual = Array(instance.attributes).map { |attribute| attribute.name.to_s }
            .select { |field| CONTRACT_FIELDS.include?(field) }
          if actual != present
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} fields are out of canonical order",
              document: document, position: instance.source_position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          diagnostics.concat(construct_diagnostics(instance, document, fields, label,
                                                   name: name, version: version,
                                                   namespace: namespace, uri: uri))
          diagnostics
        end

        def construct_diagnostics(instance, document, fields, label, name:, version:, namespace:, uri:)
          diagnostics = []
          raw = attribute_raw_value(instance, "constructs")
          position = fields["constructs"]&.source_position || instance.source_position
          unless raw.is_a?(Array)
            if !raw.nil?
              diagnostics << diagnostic(
                "LML-PROF-MANIFEST-INVALID",
                "profile manifest #{label} constructs must be a list of construct names",
                document: document, position: position,
                profile: name, version: version, namespace: namespace, uri: uri
              )
            end
            return diagnostics
          end
          if raw.any? { |item| !item.is_a?(String) && !item.is_a?(Symbol) }
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} constructs must be a list of construct names",
              document: document, position: position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
            return diagnostics
          end
          constructs = raw.map(&:to_s)
          if constructs != constructs.sort
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} constructs are not sorted ascending",
              document: document, position: position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          if constructs.uniq.length != constructs.length
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile manifest #{label} constructs contain duplicates",
              document: document, position: position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          declared = model_package_classes(document, namespace)
          constructs.each do |construct|
            match = CONSTRUCT_PATTERN.match(construct)
            unless match
              diagnostics << diagnostic(
                "LML-PROF-MANIFEST-INVALID",
                "profile manifest #{label} construct '#{construct}' is not <prefix>::<Class>",
                document: document, position: position,
                profile: name, version: version, namespace: namespace, uri: uri
              )
              next
            end
            if !namespace.empty? && match[1] != namespace
              diagnostics << diagnostic(
                "LML-PROF-CONSTRUCT-UNKNOWN",
                "profile manifest #{label} construct '#{construct}' does not resolve to a class of the profile model package",
                document: document, position: position,
                profile: name, version: version, namespace: namespace, uri: uri
              )
              next
            end
            next if declared.include?(match[2])

            diagnostics << diagnostic(
              "LML-PROF-CONSTRUCT-UNKNOWN",
              "profile manifest #{label} construct '#{construct}' does not resolve to a class of the profile model package",
              document: document, position: position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end

          # The profile model package declares the `Profile` class.
          if !namespace.empty? && !model_package_classes(document, namespace).empty? &&
              !model_package_classes(document, namespace).include?("Profile")
            diagnostics << diagnostic(
              "LML-PROF-MANIFEST-INVALID",
              "profile model package for '#{namespace}' lacks class Profile",
              document: document, position: instance.source_position,
              profile: name, version: version, namespace: namespace, uri: uri
            )
          end
          diagnostics
        end

        def reserved_namespace_diagnostics(namespace, uri, document: nil, position: nil,
                                              profile: nil, version: nil)
          diagnostics = []
          reserved = RESERVED_NAMESPACES[namespace]
          if reserved && !uri.empty? && uri != reserved["uri"]
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "reserved profile prefix '#{namespace}' must bind URI '#{reserved['uri']}', got '#{uri}'",
              document: document, position: position,
              profile: profile, version: version, namespace: namespace, uri: uri
            )
          end
          RESERVED_NAMESPACES.each_value do |entry|
            next unless uri == entry["uri"] && !namespace.empty? && namespace != entry["prefix"]

            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "reserved namespace URI '#{uri}' must be bound to prefix '#{entry['prefix']}', got '#{namespace}'",
              document: document, position: position,
              profile: profile, version: version, namespace: namespace, uri: uri
            )
          end
          diagnostics
        end

        def duplicate_manifest_diagnostics(instances, document)
          profiles = instances.map do |instance|
            { name: attribute_string(instance, "name"),
              version: attribute_string(instance, "version"),
              position: instance.source_position }
          end
          diagnostics = []
          profiles.group_by { |entry| entry[:name] }.each do |name, entries|
            next if name.empty? || entries.length == 1

            versions = entries.map { |entry| entry[:version] }.uniq
            message =
              if versions.length > 1
                "profile '#{name}' declares conflicting manifest versions: #{versions.join(', ')}"
              else
                "profile '#{name}' declares duplicate manifest version '#{versions.first}'"
              end
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              message,
              document: document,
              position: entries.last[:position],
              profile: name, version: versions.first
            )
          end
          diagnostics
        end

        def instance_label(instance)
          name = instance.name.to_s
          name.empty? ? "'#{instance.type}'" : "'#{name}'"
        end

        def attribute_node(instance, name)
          Array(instance.attributes).find { |attribute| attribute.name.to_s == name }
        end

        def attribute_raw_value(instance, name)
          attribute = attribute_node(instance, name)
          return nil unless attribute

          TopElementAttribute.unwrap_literal(attribute.value)
        end

        def attribute_string(instance, name)
          value = attribute_raw_value(instance, name)
          return "" if value.nil?
          return "" if value.is_a?(Hash) || value.is_a?(Array)

          value.to_s
        end

        def attribute_optional_string(instance, name)
          return nil unless attribute_node(instance, name)

          value = attribute_raw_value(instance, name)
          return nil if value.nil?
          return nil if value.is_a?(Hash) || value.is_a?(Array)

          value.to_s
        end

        def diagnostic(code, message, document: nil, position: nil, severity: nil,
                       operation: "validate", profile: nil, version: nil,
                       namespace: nil, uri: nil, delegation: nil)
          Diagnostic.build(
            code,
            message: message,
            file: document&.source_path,
            line: position&.line,
            column: position&.column,
            length: position&.length,
            severity: severity,
            operation: operation,
            profile: profile,
            version: version,
            namespace: namespace,
            uri: uri,
            delegation: delegation,
          )
        end

        def raise_manifest_error(diagnostics, fallback = nil)
          first = diagnostics.first
          message =
            if first
              "#{first.message} (#{first.code})"
            else
              fallback || "malformed profile manifest"
            end
          raise Error.new(message, code: :malformed_manifest, diagnostic: first)
        end
      end
    end

    # A parsed profile requirement of the form `<name>/<version>`, the
    # argument to `require "<name>/<version>"`.
    class ProfileRequirement
      PATTERN = /\A(?<profile>[a-z][a-z0-9-]*)\/(?<version>[0-9]+(?:\.[0-9]+)+)\z/
      LOOKS_LIKE_PATTERN = %r{\A(?<profile>[A-Za-z][A-Za-z0-9_-]*)/(?<rest>.*)\z}
      KNOWN_NAMES = %w[primmel selagraph].freeze

      attr_reader :profile, :version, :raw

      def initialize(profile:, version:, raw: nil)
        @profile = profile.to_s
        @version = version.to_s
        @raw = raw || "#{@profile}/#{@version}"
      end

      def self.parse(raw)
        text = raw.to_s.strip
        match = PATTERN.match(text)
        return nil unless match

        new(profile: match[:profile], version: match[:version], raw: text)
      end

      # Whether a `require` argument has the shape of a profile
      # requirement. A local file path (with a `.lml`/`.lutaml` suffix,
      # or a slash-separated path without a numeric version) is not one;
      # a malformed version of a known profile name is.
      def self.looks_like?(raw, known_names: KNOWN_NAMES)
        text = raw.to_s.strip
        return false if text.empty?
        return false if text.end_with?(".lml", ".lutaml")

        match = LOOKS_LIKE_PATTERN.match(text)
        return false unless match
        return true if parse(text)

        known_names.include?(match[:profile])
      end

      def to_s
        "#{profile}/#{version}"
      end

      def ==(other)
        other.is_a?(ProfileRequirement) &&
          profile == other.profile && version == other.version
      end
      alias eql? ==

      def hash
        [profile, version].hash
      end
    end

    # The registry of profile manifests. Downstream implementations
    # register their vocabulary manifest to make its capability
    # available; a document requiring a profile not in the registry is
    # still parsed, preserved, and canonically re-emitted (capability
    # reported unavailable, semantics delegated or refused).
    class ProfileRegistry
      BUILTIN_PROFILE_FILES = %w[primmel selagraph].freeze

      attr_reader :profiles

      def initialize(profiles = [])
        @profiles = []
        profiles.each { |profile| register(profile) }
      end

      # A fresh registry with the reserved profiles: primmel and
      # selagraph (namespace prefix selm).
      def self.builtin
        registry = new
        BUILTIN_PROFILE_FILES.each do |name|
          path = File.expand_path("profiles/#{name}.lml", __dir__)
          registry.register(Profile.coerce(path, require_manifest: true))
        end
        registry
      end

      # Register a profile manifest. Duplicate or conflicting
      # `name@version` entries are rejected with `LML-PROF-CONFLICT`.
      def register(source)
        profile = Profile.coerce(source, require_manifest: true)
        diagnostics = Profile.value_diagnostics(profile)
        unless diagnostics.empty?
          first = diagnostics.first
          raise Profile::Error.new(
            "#{first.message} (#{first.code})",
            code: :invalid_profile,
            diagnostic: first,
          )
        end
        existing = @profiles.find do |entry|
          entry.name == profile.name && entry.version == profile.version
        end
        if existing
          message =
            if existing.uri == profile.uri && existing.namespace == profile.namespace &&
                Array(existing.constructs) == Array(profile.constructs)
              "profile '#{profile.name}' version '#{profile.version}' is already registered"
            else
              "profile '#{profile.name}' version '#{profile.version}' conflicts " \
                "with the registered manifest (namespace '#{existing.namespace}', uri '#{existing.uri}')"
            end
          raise Profile::Error.new(message, code: :duplicate_profile)
        end
        namespace_conflict = @profiles.find do |entry|
          entry.name == profile.name &&
            entry.namespace == profile.namespace &&
            entry.uri != profile.uri
        end
        if namespace_conflict
          raise Profile::Error.new(
            "profile '#{profile.name}' version '#{profile.version}' binds namespace " \
            "'#{profile.namespace}' to #{profile.uri}, conflicting with #{namespace_conflict.uri}",
            code: :conflicting_profile_namespace,
          )
        end
        @profiles << profile
        profile
      end

      def each(&block)
        @profiles.each(&block)
      end

      include Enumerable

      def profile_names
        @profiles.map(&:name).uniq
      end

      def known_name?(name)
        text = name.to_s
        @profiles.any? { |profile| profile.name == text || profile.namespace == text }
      end

      def profiles_named(name)
        text = name.to_s
        @profiles.select { |profile| profile.name == text }
      end

      # Resolve a profile name (and optional version) to a manifest.
      def resolve(name, version = nil)
        candidates = profiles_named(name)
        return nil if candidates.empty?

        if version.nil?
          return candidates.max_by { |profile| version_key(profile.version) }
        end

        candidates.find { |profile| profile.version == version.to_s }
      end

      # Resolve a ProfileRequirement. Returns `[status, profile]` where
      # status is `:ok` or `:unknown`. The version match is exact
      # (LutaML Profile 1).
      def resolve_requirement(requirement)
        candidates = profiles_named(requirement.profile)
        return [:unknown, nil] if candidates.empty?

        matched = candidates.find { |profile| profile.version == requirement.version }
        matched ? [:ok, matched] : [:unknown, nil]
      end

      # The capability declaration of every registered profile.
      def capabilities
        @profiles.map { |profile| capability_for(profile, required: false) }
      end

      # The evaluator identifiers the built-in profiles declare.
      def evaluators
        @profiles.filter_map(&:evaluator).reject(&:empty?).uniq.sort
      end

      # A LutaML Profile 1 capability record: the profiles this
      # processor owns and the evaluator identifiers they name.
      def capability_declaration
        {
          "profiles" => capabilities,
          "evaluators" => evaluators,
        }
      end

      def capability_for(profile, required: false)
        entry = {
          "name" => profile.name,
          "version" => profile.version,
          "namespace" => profile.namespace,
          "uri" => profile.uri,
          "evaluator" => profile.evaluator,
          "constructs" => Array(profile.constructs),
          "available" => true,
        }
        entry["required"] = true if required
        entry
      end

      private

      def version_key(version)
        version.to_s.split(".").map(&:to_i)
      end
    end

    # Resolves and validates the profile requirements of a document
    # against a ProfileRegistry. Never executes profile semantics.
    class ProfileResolver
      # `requirements` are the parsed unique profile requirements,
      # `profiles` the resolved manifests, `unknown` the foreign
      # requirements, `capabilities` the per-document capability
      # declaration, and `diagnostics` the structured findings.
      Resolution = Struct.new(
        :requirements, :profiles, :unknown, :capabilities, :diagnostics,
        keyword_init: true
      ) do
        def valid?
          diagnostics.none? { |diagnostic| diagnostic.severity == "error" }
        end

        def errors
          diagnostics.select { |diagnostic| diagnostic.severity == "error" }
        end

        def warnings
          diagnostics.select { |diagnostic| diagnostic.severity == "warning" }
        end
      end

      # The result of a profile execution check: the resolution plus the
      # execution-refusal diagnostics (LutaML Profile 1, operation
      # `execute`).
      Execution = Struct.new(:resolution, :diagnostics, keyword_init: true) do
        def valid?
          diagnostics.none? { |diagnostic| diagnostic.severity == "error" }
        end

        def errors
          diagnostics.select { |diagnostic| diagnostic.severity == "error" }
        end
      end

      def initialize(registry: ProfileRegistry.builtin)
        @registry = registry
      end

      def resolve(source, path: nil)
        document = coerce_document(source, path)
        diagnostics = []
        requirements = parse_requirements(document, diagnostics)
        unique = deduplicate_requirements(requirements, document, diagnostics)
        manifest_profiles = Profile.manifests_for(document, allow_invalid: true)
        diagnostics.concat(Profile.diagnostics_for(document))
        check_manifest_conflicts(unique, manifest_profiles, document, diagnostics)
        check_namespace_declarations(document, diagnostics)

        profiles = []
        unknown = []
        capabilities = []

        unique.each do |requirement|
          status, profile = @registry.resolve_requirement(requirement)
          if status == :unknown
            unknown << requirement
            declared = manifest_profiles.find { |entry| entry.name == requirement.profile }
            namespace, uri = declared_namespace_for(document, requirement, declared)
            capability = unknown_capability(requirement, declared, namespace, uri)
            capabilities << capability
            diagnostics << diagnostic(
              "LML-PROF-UNKNOWN-PROFILE",
              "Profile #{requirement} is not implemented by this processor; " \
              "execution refused, document preserved.",
              document: document,
              operation: "validate",
              severity: "warning",
              profile: requirement.profile,
              version: requirement.version,
              namespace: namespace,
              uri: uri,
            )
            next
          end

          profiles << profile
          capabilities << @registry.capability_for(profile, required: true)
          check_namespace_declaration(document, requirement, profile, diagnostics)
          check_repeated_manifest(profile, manifest_profiles, requirement, document, diagnostics)
          check_construct_instances(document, profile, requirement, diagnostics)
        end

        manifest_profiles.each do |profile|
          next if capabilities.any? { |entry| entry["name"] == profile.name }

          entry = @registry.capability_for(profile, required: false)
          entry["available"] = false
          entry["declared"] = true
          capabilities << entry
        end

        Resolution.new(
          requirements: unique,
          profiles: profiles,
          unknown: unknown,
          capabilities: capabilities,
          diagnostics: diagnostics,
        )
      end

      # Check execution capability (operation `execute`). Never executes
      # profile semantics: unknown profiles and unknown evaluators are
      # refused with a structured diagnostic; the document remains
      # preserved for interchange.
      def check_execution(source, path: nil, delegated_evaluators: [])
        resolution = resolve(source, path: path)
        document = coerce_document(source, path)
        diagnostics = []
        resolution.requirements.each do |requirement|
          status, profile = @registry.resolve_requirement(requirement)
          if status == :unknown
            capability = resolution.capabilities.find do |entry|
              entry["name"] == requirement.profile
            end || {}
            diagnostics << diagnostic(
              "LML-PROF-UNKNOWN-PROFILE",
              "Profile #{requirement} is not implemented by this processor; " \
              "execution refused, document preserved.",
              document: document,
              operation: "execute",
              severity: "error",
              profile: requirement.profile,
              version: requirement.version,
              namespace: capability["namespace"],
              uri: capability["uri"],
            )
            next
          end
          evaluator = profile.evaluator.to_s
          next if evaluator.empty?
          next if Array(delegated_evaluators).include?(evaluator)

          diagnostics << diagnostic(
            "LML-PROF-UNKNOWN-EVALUATOR",
            "Profile #{requirement} names evaluator '#{evaluator}', which is " \
            "not implemented or delegated by this processor; execution " \
            "refused, document preserved.",
            document: document,
            operation: "execute",
            severity: "error",
            profile: profile.name,
            version: profile.version,
            namespace: profile.namespace,
            uri: profile.uri,
            delegation: evaluator,
          )
        end
        Execution.new(resolution: resolution, diagnostics: diagnostics)
      end

      private

      def coerce_document(source, path = nil)
        document =
          if source.is_a?(Document)
            source
          else
            Pipeline.call(source, resolve_includes: false)
          end
        document.source_path = File.expand_path(path) if path && !document.source_path
        document
      end

      def parse_requirements(document, diagnostics)
        requirements = []
        Array(document.requires).each do |raw|
          text = raw.to_s.strip
          if (requirement = ProfileRequirement.parse(text))
            requirements << requirement
          elsif ProfileRequirement.looks_like?(text, known_names: @registry.profile_names)
            diagnostics << diagnostic(
              "LML-PROF-UNKNOWN-PROFILE",
              "profile requirement '#{text}' is not of the form \"<name>/<version>\"",
              document: document,
              operation: "validate",
              severity: "error",
            )
          end
        end
        requirements
      end

      def deduplicate_requirements(requirements, document, diagnostics)
        seen = {}
        unique = []
        requirements.each do |requirement|
          previous = seen[requirement.profile]
          if previous.nil?
            seen[requirement.profile] = requirement
            unique << requirement
          elsif previous.version == requirement.version
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "profile '#{requirement}' is required more than once",
              document: document, operation: "validate",
              profile: requirement.profile, version: requirement.version
            )
          else
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "profile '#{requirement.profile}' is required at conflicting versions " \
              "'#{previous.version}' and '#{requirement.version}'",
              document: document, operation: "validate",
              profile: requirement.profile, version: requirement.version
            )
          end
        end
        unique
      end

      def check_manifest_conflicts(requirements, manifests, document, diagnostics)
        manifests.group_by(&:name).each do |name, entries|
          next if name.to_s.empty?

          versions = entries.map(&:version).uniq
          if versions.length > 1
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "profile '#{name}' declares conflicting manifest versions: #{versions.join(', ')}",
              document: document, operation: "validate",
              position: entries.last.source_position,
              profile: name, version: versions.first
            )
          end
          requirement = requirements.find { |entry| entry.profile == name }
          next unless requirement
          next if versions.include?(requirement.version)

          diagnostics << diagnostic(
            "LML-PROF-CONFLICT",
            "document requires profile '#{name}' version '#{requirement.version}' " \
            "but declares manifest version '#{versions.join(', ')}'",
            document: document, operation: "validate",
            position: entries.first.source_position,
            profile: name, version: requirement.version
          )
        end
      end

      def check_namespace_declarations(document, diagnostics)
        seen_prefix = {}
        seen_uri = {}
        Array(document.namespaces).each do |namespace|
          prefix = namespace.prefix.to_s
          uri = namespace.uri.to_s
          next if prefix.empty?

          if seen_prefix.key?(prefix)
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "namespace prefix '#{prefix}' is declared more than once",
              document: document, operation: "validate",
              position: namespace.source_position,
              namespace: prefix, uri: uri
            )
          end
          seen_prefix[prefix] = uri
          if !uri.empty? && seen_uri.key?(uri) && seen_uri[uri] != prefix
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "namespace URI '#{uri}' is bound to prefixes '#{seen_uri[uri]}' and '#{prefix}'",
              document: document, operation: "validate",
              position: namespace.source_position,
              namespace: prefix, uri: uri
            )
          end
          seen_uri[uri] = prefix unless uri.empty?

          reserved = Profile::RESERVED_NAMESPACES[prefix]
          if reserved && !uri.empty? && uri != reserved["uri"]
            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "reserved profile prefix '#{prefix}' must bind URI '#{reserved['uri']}', got '#{uri}'",
              document: document, operation: "validate",
              position: namespace.source_position,
              profile: reserved["profile"], namespace: prefix, uri: uri
            )
          end
          Profile::RESERVED_NAMESPACES.each_value do |entry|
            next unless uri == entry["uri"] && prefix != entry["prefix"]

            diagnostics << diagnostic(
              "LML-PROF-CONFLICT",
              "reserved namespace URI '#{uri}' must be bound to prefix '#{entry['prefix']}', got '#{prefix}'",
              document: document, operation: "validate",
              position: namespace.source_position,
              profile: entry["profile"], namespace: prefix, uri: uri
            )
          end
        end
      end

      def declared_namespace_for(document, requirement, declared)
        prefix = declared&.namespace
        prefix = Profile::PROFILE_NAMESPACES[requirement.profile] if prefix.to_s.empty?
        prefix = requirement.profile if prefix.to_s.empty?
        namespace = Array(document.namespaces).find do |entry|
          entry.prefix.to_s == prefix || entry.name.to_s == requirement.profile
        end
        return [prefix, nil] if namespace.nil?

        [namespace.prefix.to_s.empty? ? prefix : namespace.prefix.to_s,
         namespace.uri.to_s.empty? ? nil : namespace.uri.to_s]
      end

      def check_namespace_declaration(document, requirement, profile, diagnostics)
        namespace = Array(document.namespaces).find do |entry|
          entry.prefix.to_s == profile.namespace
        end
        if namespace.nil?
          diagnostics << diagnostic(
            "LML-PROF-CONFLICT",
            "profile '#{requirement}' requires a namespace declaration for prefix '#{profile.namespace}'",
            document: document, operation: "validate",
            profile: requirement.profile, version: requirement.version,
            namespace: profile.namespace, uri: profile.uri
          )
          return
        end
        uri = namespace.uri.to_s
        return if uri.empty? || uri == profile.uri

        diagnostics << diagnostic(
          "LML-PROF-CONFLICT",
          "namespace '#{profile.namespace}' declares URI '#{uri}' but profile " \
          "'#{profile.name}' binds '#{profile.uri}'",
          document: document, operation: "validate",
          position: namespace.source_position,
          profile: requirement.profile, version: requirement.version,
          namespace: profile.namespace, uri: uri
        )
      end

      def check_repeated_manifest(profile, manifests, requirement, document, diagnostics)
        manifests.each do |manifest|
          next unless manifest.name == profile.name && manifest.version == profile.version
          next if same_profile?(manifest, profile)

          diagnostics << diagnostic(
            "LML-PROF-CONFLICT",
            "document declares a manifest for '#{requirement}' that differs from " \
            "the registered manifest",
            document: document, operation: "validate",
            position: manifest.source_position,
            profile: profile.name, version: profile.version,
            namespace: profile.namespace, uri: profile.uri
          )
        end
      end

      def same_profile?(left, right)
        left.name.to_s == right.name.to_s &&
          left.version.to_s == right.version.to_s &&
          left.namespace.to_s == right.namespace.to_s &&
          left.uri.to_s == right.uri.to_s &&
          left.evaluator.to_s == right.evaluator.to_s &&
          Array(left.constructs).map(&:to_s) == Array(right.constructs).map(&:to_s)
      end

      def check_construct_instances(document, profile, requirement, diagnostics)
        constructs = Array(profile.constructs).map(&:to_s)
        each_instance(document) do |instance|
          type = instance.type.to_s
          prefix, klass = type.split("::", 2)
          next unless klass && prefix == profile.namespace
          next if klass == "Profile"
          next if constructs.include?(type)

          diagnostics << diagnostic(
            "LML-PROF-CONSTRUCT-UNKNOWN",
            "instance '#{instance.name}' uses construct '#{type}' not listed in " \
            "profile '#{requirement}' constructs",
            document: document, operation: "validate",
            position: instance.source_position,
            profile: requirement.profile, version: requirement.version,
            namespace: profile.namespace, uri: profile.uri
          )
        end
      end

      def each_instance(document, &block)
        yield document.instance if document.instance
        Array(document.instances&.instances).each do |instance|
          walk_instance(instance, &block)
        end
      end

      def walk_instance(instance, &block)
        yield instance
        Array(instance.attributes).each do |attribute|
          Array(attribute.instances).each { |nested| walk_instance(nested, &block) }
        end
        walk_instance(instance.instance, &block) if instance.instance
      end

      def unknown_capability(requirement, declared, namespace, uri)
        {
          "name" => requirement.profile,
          "version" => declared ? declared.version : requirement.version,
          "namespace" => dec(declared&.namespace, namespace),
          "uri" => dec(declared&.uri, uri),
          "evaluator" => declared&.evaluator,
          "constructs" => declared ? Array(declared.constructs) : [],
          "available" => false,
          "required" => true,
        }.merge(declared ? { "declared" => true } : {})
      end

      def dec(*values)
        values.find { |value| !value.nil? }
      end

      def diagnostic(code, message, document: nil, position: nil, severity: nil,
                     operation: "validate", profile: nil, version: nil,
                     namespace: nil, uri: nil, delegation: nil)
        Diagnostic.build(
          code,
          message: message,
          file: document&.source_path,
          line: position&.line,
          column: position&.column,
          length: position&.length,
          severity: severity,
          operation: operation,
          profile: profile,
          version: version,
          namespace: namespace,
          uri: uri,
          delegation: delegation,
        )
      end
    end
  end
end
