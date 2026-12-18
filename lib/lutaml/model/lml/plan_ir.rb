# frozen_string_literal: true

module Lutaml
  module Model
    module Lml
      # The version-stamped portable plan IR envelope.
      #
      # A Bundle already carries the per-document and bundle schema
      # versions (`lml: 2`, `lml_bundle: 1`). PlanIR is the binding-target
      # surface that wraps a bundle in an explicit plan stamp:
      #
      #   {
      #     "plan_ir" => "lml-plan-ir",
      #     "plan_version" => 1,
      #     "bundle" => { ... the Bundle#to_h ... },
      #     "bundle_checksum" => "sha256:..."
      #   }
      #
      # Readers refuse a missing, stale, or mismatched stamp with a
      # structured RejectedError (:unsupported_version /
      # :checksum_mismatch / :invalid_document) before materializing
      # anything, rather than misinterpreting an older plan shape.
      class PlanIR
        IR_ID = "lml-plan-ir"
        VERSION = 1
        MINIMUM_SUPPORTED_VERSION = 1
        SUPPORTED_VERSIONS = [1].freeze
        ENVELOPE_KEYS = %w[plan_ir plan_version bundle bundle_checksum].freeze

        attr_reader :bundle, :plan_version

        class << self
          def export(roots, register: nil, provenance: nil, value_declarations: nil,
                     default_bindings: nil, polymorphic_bindings: nil)
            bundle = Lml.export_bundle(
              roots,
              register: register,
              provenance: provenance,
              value_declarations: value_declarations,
              default_bindings: default_bindings,
              polymorphic_bindings: polymorphic_bindings,
            )
            wrap(bundle)
          end

          def wrap(bundle)
            raise ArgumentError, "PlanIR.wrap expects a Bundle" unless bundle.is_a?(Bundle)

            new(bundle)
          end

          # Whether +source+ is a plan IR rather than a bare bundle
          # document. Strings are inspected only when they parse as a
          # JSON object carrying the `plan_ir` key.
          def envelope?(source)
            case source
            when PlanIR then true
            when ::Hash then source.key?("plan_ir") || source.key?(:plan_ir)
            when ::String
              hash = parse_json(source)
              hash.is_a?(::Hash) && hash.key?("plan_ir")
            else false
            end
          end

          # Validate and load a plan IR envelope (PlanIR, Hash, or JSON
          # text). Refuses a stale or mismatched stamp loudly.
          #
          # @return [PlanIR]
          # @raise [RejectedError] with reason :unsupported_version for a
          #   missing, stale, or mismatched plan_version; :checksum_mismatch
          #   for a bundle checksum mismatch; :invalid_document for a
          #   malformed envelope
          def load(source)
            return source if source.is_a?(PlanIR) && source.plan_version == VERSION

            tree = case source
                   when PlanIR then source.to_h
                   when ::String then parse_json(source)
                   when ::Hash then source
                   else
                     raise RejectedError.new(:invalid_document, "plan_ir",
                                             "plan IR must be an object", import: true)
                   end
            validate_tree(tree)
          rescue RejectedError => e
            raise e.as_import
          end

          alias from_hash load

          # The strict reader behind .load. Also used by Importer for
          # envelope detection.
          def validate_tree(tree)
            unless tree.is_a?(::Hash)
              raise RejectedError.new(:invalid_document, "plan_ir",
                                      "plan IR must be an object", import: true)
            end
            unknown = tree.keys.map(&:to_s) - ENVELOPE_KEYS
            unless unknown.empty?
              raise RejectedError.new(:invalid_document, "plan_ir",
                                      "unknown plan IR key(s): #{unknown.sort.join(', ')}", import: true)
            end
            validate_identity(tree)
            version = validate_version(tree)
            bundle = attach_bundle(tree)
            validate_checksum_field(tree, bundle)
            new(bundle, plan_version: version)
          end

          # Import a plan IR into fresh Ruby model classes.
          def import(source, namespace: nil, type_bindings: {})
            plan = load(source)
            Importer.import(plan.bundle, namespace: namespace,
                                         type_bindings: type_bindings)
          end

          def verify_materialization(source, namespace: nil, type_bindings: {})
            plan = load(source)
            RoundTrip.verify_materialization(plan.bundle, namespace: namespace,
                                                          type_bindings: type_bindings)
          end

          private

          def parse_json(text)
            return nil unless text.is_a?(::String)

            text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
            Lutaml::Model::Config.adapter_for(:json).parse(text, max_nesting: false)
          rescue JSON::ParserError => e
            raise RejectedError.new(:invalid_document, "plan_ir",
                                    "not valid JSON: #{e.message.lines.first.to_s.strip}", import: true)
          end

          def validate_identity(tree)
            kind = tree["plan_ir"]
            if kind.nil?
              raise RejectedError.new(:invalid_document, "plan_ir",
                                      "plan IR is missing its plan_ir identity", import: true)
            end
            return if kind == IR_ID

            raise RejectedError.new(:invalid_document, "plan_ir",
                                    "unknown plan IR kind #{RejectedError.show(kind)} " \
                                    "(expected #{IR_ID.inspect})", import: true)
          end

          def validate_version(tree)
            unless tree.key?("plan_version")
              raise RejectedError.new(
                :unsupported_version, "plan_ir",
                "plan IR carries no plan_version stamp; this build supports #{SUPPORTED_VERSIONS.join(', ')}",
                location: "/plan_version", import: true
              )
            end
            version = tree["plan_version"]
            unless version.is_a?(::Integer)
              raise RejectedError.new(:unsupported_version, "plan_ir",
                                      "plan_version #{RejectedError.show(version)} is not an integer",
                                      location: "/plan_version", import: true)
            end
            return version if SUPPORTED_VERSIONS.include?(version)

            detail = if version < MINIMUM_SUPPORTED_VERSION
                       "stale plan IR version #{version} is refused; " \
                         "this build requires version #{VERSION}"
                     else
                       "plan IR version #{version} is mismatched; " \
                         "this build supports #{SUPPORTED_VERSIONS.join(', ')}"
                     end
            raise RejectedError.new(:unsupported_version, "plan_ir", detail,
                                    location: "/plan_version", import: true)
          end

          def attach_bundle(tree)
            unless tree.key?("bundle")
              raise RejectedError.new(:invalid_document, "plan_ir",
                                      "missing bundle", location: "/bundle", import: true)
            end
            validated = DocumentValidator.validate!(tree["bundle"], kind: :bundle)
            Bundle.new(
              roots: validated["roots"],
              models: validated["models"],
              value_types: validated["value_types"] || {},
              capabilities: validated["capabilities"],
              provenance: validated["provenance"],
            )
          end

          def validate_checksum_field(tree, bundle)
            return unless tree.key?("bundle_checksum")

            expected = tree["bundle_checksum"]
            unless expected.is_a?(::String)
              raise RejectedError.new(:invalid_document, "plan_ir",
                                      "bundle_checksum must be a string",
                                      location: "/bundle_checksum", import: true)
            end
            return if expected == bundle.checksum

            raise RejectedError.new(:checksum_mismatch, "plan_ir",
                                    "bundle_checksum #{expected} does not match its bundle " \
                                    "(#{bundle.checksum})", location: "/bundle_checksum", import: true)
          end
        end

        def initialize(bundle, plan_version: VERSION)
          @bundle = bundle
          @plan_version = plan_version
        end

        def to_h
          {
            "plan_ir" => IR_ID,
            "plan_version" => plan_version,
            "bundle" => bundle.to_h,
            "bundle_checksum" => bundle.checksum,
          }
        end

        def to_json(*)
          Lutaml::Model::Config.adapter_for(:json).generate(to_h)
        end

        def canonical_json
          Lutaml::Model::Config.adapter_for(:json).generate(canonicalize(to_h))
        end

        def checksum
          require "digest"
          "sha256:#{Digest::SHA256.hexdigest(canonical_json)}"
        end

        def ==(other)
          other.is_a?(PlanIR) && canonical_json == other.canonical_json
        end
        alias eql? ==

        def hash
          canonical_json.hash
        end

        private

        def canonicalize(node)
          case node
          when ::Hash
            node.keys.sort_by(&:to_s).to_h do |key|
              [key.to_s, canonicalize(node[key])]
            end
          when ::Array then node.map { |item| canonicalize(item) }
          else node
          end
        end
      end
    end
  end
end
