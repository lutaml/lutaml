# frozen_string_literal: true

require "digest"
require "json"

module Lutaml
  module Contract
    # Canonical JSON forms and SHA-256 identities used by contract
    # artifacts, signature envelopes and validation receipts.
    #
    # Two canonicalizations are named in every signed artifact:
    #
    # * +rfc8785-jcs+ — RFC 8785 JSON Canonicalization Scheme (through
    #   Canon::Json::JCS) for contract documents: JSON Schema, MCP, ODCS,
    #   receipts and other I-JSON data.
    # * +lutaml-lml-bundle-canonical-v1+ — the LML bundle's own canonical
    #   form (Bundle#canonical_json), which is the exact byte form the
    #   bundle checksum hashes and existing pinned identities depend on.
    # * +octets+ — raw bytes for payloads that are not JSON.
    module Canonical
      JCS = "rfc8785-jcs"
      BUNDLE = "lutaml-lml-bundle-canonical-v1"
      OCTETS = "octets"
      PREFIX = "sha256:"

      # A payload ready to sign or verify.
      Payload = Struct.new(:bytes, :canonicalization, :type, :sha256,
                           keyword_init: true) do
        def to_h
          {
            "canonicalization" => canonicalization,
            "type" => type,
            "sha256" => sha256,
          }
        end
      end

      module_function

      # RFC 8785 canonical JSON text. The Ruby `Canon::Json::JCS` lane is
      # the cross-runtime reference (ECMAScript number spelling with
      # ties-to-even). The bundled extension's canon-rs (pinned to 0.1.2
      # by lutaml-rs 0.1.11) rounds exact float ties upward and is not
      # faster than this serializer on measured contract trees, so this
      # lane stays here (lutaml/lutaml-rs#233).
      def json(value)
        require_canon
        Canon::Json::JCS.canonicalize(value)
      rescue LoadError => e
        raise Error,
              "canonical contract JSON requires a canon gem with " \
              "Canon::Json::JCS (#{e.message})"
      rescue Canon::Json::JCS::Error => e
        raise Error, "value is not canonical JSON: #{e.message}"
      end

      # Parse JSON text under RFC 8785 / I-JSON rules: duplicate object
      # keys are refused rather than silently collapsed.
      def parse_json(text)
        require_canon
        Canon::Json::JCS.parse_document(text)
      rescue LoadError => e
        raise Error,
              "canonical contract JSON requires a canon gem with " \
              "Canon::Json::JCS (#{e.message})"
      rescue Canon::Json::JCS::Error => e
        raise Error, "input is not valid I-JSON: #{e.message}"
      end

      def require_canon
        require "canon"
        require "canon/json/jcs"
      end

      # SHA-256 digest of the RFC 8785 canonical form.
      def digest(value)
        digest_bytes(json(value).b)
      end

      # SHA-256 digest of raw bytes.
      def digest_bytes(bytes)
        "#{PREFIX}#{Digest::SHA256.hexdigest(bytes)}"
      end

      # Describe an artifact as the payload bytes to sign or verify.
      #
      # The canonicalization is chosen from the artifact's own type, never
      # from an untrusted envelope, so a verifier can refuse a downgrade.
      def payload(artifact, type: nil)
        case artifact
        when ::Hash, ::Array
          json_payload(artifact, type || "json")
        when ::String
          octet_payload(artifact)
        else
          structured_payload(artifact)
        end
      end

      def json_payload(value, type)
        bytes = json(value).b
        Payload.new(bytes: bytes, canonicalization: JCS, type: type,
                    sha256: digest_bytes(bytes))
      end

      def octet_payload(text)
        bytes = text.b
        Payload.new(bytes: bytes, canonicalization: OCTETS, type: "octets",
                    sha256: digest_bytes(bytes))
      end

      def bundle_payload(bundle)
        bytes = bundle.canonical_json.b
        Payload.new(bytes: bytes, canonicalization: BUNDLE,
                    type: "lml-bundle", sha256: digest_bytes(bytes))
      end

      def structured_payload(artifact)
        if defined?(::Lutaml::Model::Lml::Bundle) &&
            artifact.is_a?(::Lutaml::Model::Lml::Bundle)
          return bundle_payload(artifact)
        end

        if defined?(::Lutaml::Model::Lml::PlanIR) &&
            artifact.is_a?(::Lutaml::Model::Lml::PlanIR)
          return json_payload(artifact.to_h, "lml-plan-ir")
        end

        raise ArgumentError,
              "cannot canonicalize #{artifact.class}; expected a LML bundle, " \
              "plan IR, JSON data or raw bytes"
      end

      # Load a file as a signable payload, detecting the artifact type the
      # same way for signing and verification.
      def payload_from_file(path)
        raw = File.binread(path)
        text = raw.dup.force_encoding(::Encoding::UTF_8)
        return octet_payload(raw) unless text.valid_encoding?

        tree = detect_json_tree(text)
        return octet_payload(raw) if tree.equal?(UNDETECTED)

        from_tree(tree)
      end

      UNDETECTED = Object.new.freeze
      private_constant :UNDETECTED

      def detect_json_tree(text)
        stripped = text.lstrip
        return UNDETECTED unless stripped.start_with?("{", "[")

        require_canon
        Canon::Json::JCS.parse_document(stripped)
      rescue LoadError, StandardError
        UNDETECTED
      end

      def from_tree(tree)
        if tree.is_a?(::Hash) && tree.key?("lml_bundle")
          return bundle_payload(bundle_from_tree(tree))
        end
        if tree.is_a?(::Hash) && tree.key?("plan_ir")
          return json_payload(tree, "lml-plan-ir")
        end

        json_payload(tree, "json")
      end

      def bundle_from_tree(tree)
        Lutaml::Model::Lml::Importer.bundle(tree)
      end
    end
  end
end
