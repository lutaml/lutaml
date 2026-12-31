# frozen_string_literal: true

require "base64"
require "json"
require "openssl"

module Lutaml
  module Contract
    # Detached JWS signature envelopes over canonical LML bundles and
    # contract artifacts (lutaml/lutaml#2101).
    #
    # Format (RFC 7515 flattened JWS with a detached payload):
    #
    #   {
    #     "lutaml_signature": 1,
    #     "protected": "<base64url JCS(header)>",
    #     "signature": "<base64url signature>"
    #   }
    #
    # The signing input is ASCII(protected) || "." ||
    # ASCII(base64url(canonical payload bytes)). The protected header
    # names the algorithm (EdDSA for Ed25519, ES256 for P-256 ECDSA), the
    # key id, the payload type, the canonicalization that produced the
    # payload bytes, and their SHA-256 digest.
    #
    # Security boundaries:
    # * The verifier chooses the canonicalization from the artifact's own
    #   type, never from the envelope; a mismatch is refused, so an
    #   attacker cannot downgrade a canonical bundle signature to raw
    #   bytes.
    # * The protected header is a closed field set; critical headers and
    #   embedded keys are refused.
    # * Keys are supplied as PEM or JWK through files or environment
    #   variables. Private key material is never copied into an envelope
    #   or an error message.
    # * A keyring entry marked "revoked": true is refused by verification;
    #   multiple keys with distinct kids provide rotation.
    # * Ed25519 signatures are deterministic; ECDSA (ES256) signatures are
    #   randomized, so only the canonical digest is byte-stable for ES256.
    module Signature
      ENVELOPE_VERSION = 1
      ENVELOPE_KEYS = %w[lutaml_signature protected signature].freeze
      HEADER_KEYS = %w[alg kid typ lutaml_sig payload_type
                       payload_canonicalization payload_sha256].freeze
      SUPPORTED_ALGORITHMS = %w[EdDSA ES256].freeze
      TYP = "lutaml-signature+jws"
      DIGEST = /\Asha256:[0-9a-f]{64}\z/
      ED25519_SPKI_PREFIX = "\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00".b
      ED25519_PKCS8_PREFIX = "\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20".b
      EC_P256_SPKI_PREFIX =
        "\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48" \
        "\xce\x3d\x03\x01\x07\x03\x42\x00".b
      P256_OID = "1.2.840.10045.3.1.7"

      # A verified signature's bound identity.
      Verification = Struct.new(:kid, :alg, :payload_type, :canonicalization,
                                :payload_sha256, keyword_init: true) do
        def to_h
          {
            "verified" => true,
            "kid" => kid,
            "alg" => alg,
            "payload_type" => payload_type,
            "canonicalization" => canonicalization,
            "payload_sha256" => payload_sha256,
          }
        end
      end

      module_function

      # --- signing -------------------------------------------------------

      # Sign an artifact (LML bundle, plan IR, JSON data, raw bytes, or a
      # Canonical::Payload).
      #
      # @param key [Key, Keyring, String, nil] a key, keyring, or a spec
      #   resolving to PEM text, a PEM/JWK path, or JWK JSON
      # @param keyring [Keyring, String, nil] alternative to +key+
      # @param kid [String, nil] select a signing key by key id
      # @param env [String, nil] environment variable holding a key spec
      # @return [Envelope]
      def sign(artifact, key: nil, keyring: nil, kid: nil, env: nil)
        spec = key || keyring || env_value(env)
        if spec.nil?
          raise SignatureError.new(
            :missing_key,
            "provide a signing key (--key) or set the signing key environment variable",
          )
        end
        ring = Keyring.coerce(spec)
        signer = select_signing_key(ring, kid)
        payload = artifact.is_a?(Canonical::Payload) ? artifact : Canonical.payload(artifact)
        sign_payload(payload, signer, kid: kid)
      end

      def sign_payload(payload, key, kid: nil)
        unless key.private?
          raise SignatureError.new(:not_a_private_key,
                                   "signing requires a private key")
        end

        header = {
          "alg" => key.alg,
          "kid" => kid || key.kid,
          "typ" => TYP,
          "lutaml_sig" => ENVELOPE_VERSION,
          "payload_type" => payload.type,
          "payload_canonicalization" => payload.canonicalization,
          "payload_sha256" => payload.sha256,
        }
        protected_b64 = b64url_encode(Canonical.json(header))
        signing_input = "#{protected_b64}.#{b64url_encode(payload.bytes)}"
        Envelope.new(protected_header: header, protected_b64: protected_b64,
                     signature: key.sign(signing_input))
      end

      def select_signing_key(ring, kid)
        if kid
          key = ring.find(kid)
          unless key.private?
            raise SignatureError.new(:not_a_private_key,
                                     "key #{kid.inspect} has no private component")
          end
          return key
        end

        candidates = ring.keys.select { |key| key.private? && !key.revoked? }
        return candidates.first if candidates.size == 1
        if candidates.empty?
          raise SignatureError.new(:not_a_private_key,
                                   "no private signing key in the supplied key material")
        end

        raise SignatureError.new(
          :ambiguous_key,
          "multiple private keys are available; select one with --kid " \
          "(#{candidates.map(&:kid).join(', ')})",
        )
      end

      # --- verification --------------------------------------------------

      # Verify a detached signature; raises SignatureError on any
      # mismatch and returns a Verification on success.
      def verify!(artifact, signature, keys: nil, env: nil)
        payload = artifact.is_a?(Canonical::Payload) ? artifact : Canonical.payload(artifact)
        verify_payload!(payload, signature, keys: keys, env: env)
      end

      def verify_payload!(payload, signature, keys: nil, env: nil)
        envelope = Envelope.parse(signature)
        header = envelope.protected_header
        validate_header!(header)
        if header["payload_canonicalization"] != payload.canonicalization ||
            header["payload_type"] != payload.type
          raise SignatureError.new(
            :canonicalization_mismatch,
            "envelope names #{header['payload_type']}/" \
            "#{header['payload_canonicalization']}, payload is " \
            "#{payload.type}/#{payload.canonicalization}",
          )
        end
        unless header["payload_sha256"] == payload.sha256
          raise SignatureError.new(
            :payload_mismatch,
            "signed digest #{header['payload_sha256']} does not match " \
            "payload #{payload.sha256}",
          )
        end

        ring = verification_keyring(keys, env)
        key = ring.find(header["kid"])
        unless key.alg == header["alg"]
          raise SignatureError.new(
            :algorithm_mismatch,
            "envelope alg #{header['alg']} does not match key alg #{key.alg}",
          )
        end
        signing_input = "#{envelope.protected_b64}.#{b64url_encode(payload.bytes)}"
        unless key.verify(signing_input, envelope.signature)
          raise SignatureError.new(
            :invalid_signature,
            "signature does not verify for kid #{header['kid'].inspect}",
          )
        end

        Verification.new(kid: key.kid, alg: header["alg"],
                         payload_type: payload.type,
                         canonicalization: payload.canonicalization,
                         payload_sha256: payload.sha256)
      end

      def verification_keyring(keys, env)
        spec = keys || env_value(env)
        if spec.nil?
          raise SignatureError.new(
            :missing_key,
            "provide verification keys (--key or --keyring) or set " \
            "LUTAML_KEYRING",
          )
        end
        Keyring.coerce(spec)
      end

      def validate_header!(header)
        unless header.is_a?(::Hash)
          raise SignatureError.new(:malformed_envelope, "protected header is not an object")
        end

        unknown = header.keys - HEADER_KEYS
        unless unknown.empty?
          raise SignatureError.new(:malformed_envelope,
                                   "unknown protected header field(s): #{unknown.sort.join(', ')}")
        end
        missing = HEADER_KEYS - header.keys
        unless missing.empty?
          raise SignatureError.new(:malformed_envelope,
                                   "missing protected header field(s): #{missing.sort.join(', ')}")
        end
        unless header["lutaml_sig"] == ENVELOPE_VERSION
          raise SignatureError.new(:unsupported_version,
                                   "unsupported lutaml_sig #{header['lutaml_sig'].inspect}")
        end
        unless header["typ"] == TYP
          raise SignatureError.new(:malformed_envelope,
                                   "unexpected typ #{header['typ'].inspect}")
        end
        unless SUPPORTED_ALGORITHMS.include?(header["alg"])
          raise SignatureError.new(:unsupported_algorithm,
                                   "unsupported alg #{header['alg'].inspect}")
        end
        unless header["kid"].is_a?(::String) && !header["kid"].empty?
          raise SignatureError.new(:malformed_envelope, "kid must be a non-empty string")
        end
        unless header["payload_type"].is_a?(::String) && !header["payload_type"].empty?
          raise SignatureError.new(:malformed_envelope, "payload_type must be a non-empty string")
        end
        unless [Canonical::JCS, Canonical::BUNDLE, Canonical::OCTETS].include?(header["payload_canonicalization"])
          raise SignatureError.new(:unsupported_canonicalization,
                                   "unsupported canonicalization #{header['payload_canonicalization'].inspect}")
        end
        unless header["payload_sha256"].is_a?(::String) && DIGEST.match?(header["payload_sha256"])
          raise SignatureError.new(:malformed_envelope, "payload_sha256 must be a sha256 digest")
        end
      end

      # --- helpers -------------------------------------------------------

      def env_value(name)
        return nil if name.nil?

        value = ENV.fetch(name, nil)
        value.nil? || value.empty? ? nil : value
      end

      def b64url_encode(bytes)
        Base64.urlsafe_encode64(bytes, padding: false)
      end

      def b64url_decode(text)
        unless text.is_a?(::String) && /\A[A-Za-z0-9_-]+\z/.match?(text)
          raise SignatureError.new(:malformed_envelope, "invalid base64url")
        end

        padded = text + ("=" * ((4 - (text.length % 4)) % 4))
        Base64.urlsafe_decode64(padded)
      rescue ArgumentError
        raise SignatureError.new(:malformed_envelope, "invalid base64url")
      end

      # A signing or verification key with a stable RFC 7638 key id.
      class Key
        attr_reader :kid, :alg, :revoked

        def initialize(pkey, kid: nil, alg: nil, revoked: false)
          @pkey = pkey
          @public = OpenSSL::PKey.read(pkey.public_to_pem)
          @alg = alg || detect_alg(@public.public_to_der.b)
          @private = private_component?(pkey)
          @kid = kid || thumbprint
          @revoked = revoked == true
          freeze
        end

        def self.generate(alg = "EdDSA", kid: nil)
          pkey = case alg.to_s
                 when "EdDSA", "Ed25519" then OpenSSL::PKey.generate_key("ED25519")
                 when "ES256" then OpenSSL::PKey::EC.generate("prime256v1")
                 else
                   raise SignatureError.new(:unsupported_algorithm,
                                            "cannot generate #{alg.inspect}; use EdDSA or ES256")
                 end
          new(pkey, kid: kid)
        end

        def self.from_pem(pem, kid: nil, revoked: false)
          new(OpenSSL::PKey.read(pem), kid: kid, revoked: revoked)
        rescue OpenSSL::PKey::PKeyError, ArgumentError
          raise SignatureError.new(:invalid_key, "unreadable PEM key")
        end

        def self.from_jwk(jwk, revoked: false)
          jwk = stringify(jwk)
          pkey = pkey_from_jwk(jwk)
          new(pkey, kid: jwk["kid"], revoked: revoked)
        rescue OpenSSL::PKey::PKeyError, ArgumentError, OpenSSL::ASN1::ASN1Error
          raise SignatureError.new(:invalid_key, "malformed JWK")
        end

        def self.stringify(value)
          case value
          when ::Hash then value.each_with_object({}) { |(k, v), out| out[k.to_s] = v }
          else raise SignatureError.new(:invalid_key, "JWK must be an object")
          end
        end

        def self.pkey_from_jwk(jwk)
          case jwk["kty"]
          when "OKP"
            unless jwk["crv"] == "Ed25519"
              raise SignatureError.new(:invalid_key,
                                       "unsupported OKP curve #{jwk['crv'].inspect}")
            end
            der = if jwk["d"]
                    ED25519_PKCS8_PREFIX + raw_bytes(jwk["d"], 32)
                  else
                    ED25519_SPKI_PREFIX + raw_bytes(jwk["x"], 32)
                  end
            OpenSSL::PKey.read(der)
          when "EC"
            unless jwk["crv"] == "P-256"
              raise SignatureError.new(:invalid_key,
                                       "unsupported EC curve #{jwk['crv'].inspect}")
            end
            der = if jwk["d"]
                    ec_private_der(jwk)
                  else
                    EC_P256_SPKI_PREFIX + "\x04".b +
                      raw_bytes(jwk["x"], 32) + raw_bytes(jwk["y"], 32)
                  end
            OpenSSL::PKey.read(der)
          else
            raise SignatureError.new(:invalid_key,
                                     "unsupported JWK kty #{jwk['kty'].inspect}")
          end
        end

        def self.raw_bytes(text, length)
          bytes = Base64.urlsafe_decode64(complete_padding(text.to_s))
          unless bytes.bytesize == length
            raise SignatureError.new(:invalid_key, "JWK coordinate has the wrong length")
          end

          bytes
        rescue ArgumentError
          raise SignatureError.new(:invalid_key, "JWK coordinate is not base64url")
        end

        def self.complete_padding(text)
          text + ("=" * ((4 - (text.length % 4)) % 4))
        end

        # SEC1 ECPrivateKey (RFC 5915) with explicit [0] parameters and
        # optional [1] public key; OpenSSL::PKey.read auto-detects it.
        def self.ec_private_der(jwk)
          d = raw_bytes(jwk["d"], 32)
          parts = [
            OpenSSL::ASN1::Integer.new(1),
            OpenSSL::ASN1::OctetString.new(d),
            OpenSSL::ASN1::ObjectId.new(P256_OID, 0, :EXPLICIT, :CONTEXT_SPECIFIC),
          ]
          if jwk["x"] && jwk["y"]
            point = "\x04".b + raw_bytes(jwk["x"], 32) + raw_bytes(jwk["y"], 32)
            parts << OpenSSL::ASN1::BitString.new(point, 1, :EXPLICIT, :CONTEXT_SPECIFIC)
          end
          OpenSSL::ASN1::Sequence.new(parts).to_der
        end

        def private?
          @private
        end

        def revoked?
          @revoked
        end

        def public_jwk
          if alg == "EdDSA"
            { "kty" => "OKP", "crv" => "Ed25519", "x" => b64(public_x), "kid" => kid }
          else
            {
              "kty" => "EC", "crv" => "P-256",
              "x" => b64(public_x), "y" => b64(public_y), "kid" => kid
            }
          end
        end

        def public_pem
          @public.public_to_pem
        end

        def sign(data)
          raise SignatureError.new(:not_a_private_key, "key #{kid.inspect} has no private component") unless private?

          if alg == "EdDSA"
            @pkey.sign(nil, data)
          else
            der_to_raw(@pkey.sign(OpenSSL::Digest.new("SHA256"), data))
          end
        rescue OpenSSL::PKey::PKeyError => e
          raise SignatureError.new(:signing_failed, e.message)
        end

        def verify(data, signature)
          return false if signature.nil? || signature.bytesize != 64

          if alg == "EdDSA"
            @public.verify(nil, signature, data)
          else
            @public.verify(OpenSSL::Digest.new("SHA256"), raw_to_der(signature), data)
          end
        rescue OpenSSL::PKey::PKeyError, OpenSSL::ASN1::ASN1Error
          false
        end

        def inspect
          "#<Lutaml::Contract::Signature::Key kid=#{kid} alg=#{alg} " \
            "private=#{private?} revoked=#{revoked?}>"
        end

        private

        def detect_alg(der)
          if der.start_with?(ED25519_SPKI_PREFIX)
            "EdDSA"
          elsif der.start_with?(EC_P256_SPKI_PREFIX)
            "ES256"
          else
            raise SignatureError.new(
              :unsupported_algorithm,
              "only Ed25519 (EdDSA) and P-256 (ES256) keys are supported",
            )
          end
        end

        def private_component?(pkey)
          pkey.private_to_pem
          true
        rescue OpenSSL::PKey::PKeyError, NoMethodError
          false
        end

        def public_der
          @public.public_to_der.b
        end

        def public_x
          if alg == "EdDSA"
            public_der.byteslice(-32, 32)
          else
            public_der.byteslice(-64, 32)
          end
        end

        def public_y
          public_der.byteslice(-32, 32)
        end

        def thumbprint
          members = if alg == "EdDSA"
                      { "crv" => "Ed25519", "kty" => "OKP", "x" => b64(public_x) }
                    else
                      {
                        "crv" => "P-256", "kty" => "EC",
                        "x" => b64(public_x), "y" => b64(public_y)
                      }
                    end
          b64(OpenSSL::Digest::SHA256.digest(Canonical.json(members)))
        end

        def b64(bytes)
          Signature.b64url_encode(bytes)
        end

        def der_to_raw(der)
          sequence = OpenSSL::ASN1.decode(der)
          r = sequence.value[0].value
          s = sequence.value[1].value
          pad_integer(r) + pad_integer(s)
        end

        def pad_integer(value)
          bytes = value.to_s(2)
          ("\x00".b * (32 - bytes.bytesize)) + bytes
        end

        def raw_to_der(raw)
          r = OpenSSL::BN.new(raw.byteslice(0, 32), 2)
          s = OpenSSL::BN.new(raw.byteslice(32, 32), 2)
          OpenSSL::ASN1::Sequence.new([
                                        OpenSSL::ASN1::Integer.new(r),
                                        OpenSSL::ASN1::Integer.new(s),
                                      ]).to_der
        end
      end

      # One or more keys, with rotation (distinct kids) and revocation.
      class Keyring
        attr_reader :keys

        def initialize(keys = [])
          @keys = Array(keys).freeze
        end

        def self.coerce(spec)
          case spec
          when Keyring then spec
          when Key then new([spec])
          when ::Array then new(spec)
          when ::Hash then from_json(JSON.generate(spec))
          when ::String then from_spec(spec)
          else
            raise ArgumentError,
                  "expected a Key, Keyring, JWK/JWK Set, key list, or key spec string; got #{spec.class}"
          end
        end

        def self.from_file(path)
          text = begin
            File.read(path)
          rescue SystemCallError
            raise SignatureError.new(:invalid_key, "cannot read key file #{path}")
          end
          from_text(text)
        end

        def self.from_spec(spec)
          text = spec.to_s.strip
          if text.start_with?("-----BEGIN", "{", "[")
            return from_text(text)
          end
          return from_file(text) if !text.empty? && File.file?(text)

          from_text(text)
        end

        def self.from_text(text)
          stripped = text.to_s.strip
          if stripped.start_with?("-----BEGIN")
            new([Key.from_pem(stripped)])
          elsif stripped.start_with?("{", "[")
            from_json(stripped)
          else
            raise SignatureError.new(:invalid_key, "key material must be PEM or JWK JSON")
          end
        end

        def self.from_json(text)
          data = JSON.parse(text)
          new(entries_from(data))
        rescue JSON::ParserError
          raise SignatureError.new(:invalid_keyring, "keyring is not valid JSON")
        end

        def self.entries_from(data)
          case data
          when ::Array
            data.map { |entry| key_from_entry(entry) }
          when ::Hash
            if data.key?("keys")
              unless data["keys"].is_a?(::Array)
                raise SignatureError.new(:invalid_keyring, "keys must be an array")
              end

              data["keys"].map { |entry| key_from_entry(entry) }
            elsif data.key?("kty") || data.key?("pem")
              [key_from_entry(data)]
            else
              raise SignatureError.new(:invalid_keyring, "expected a JWK Set, JWK or key entry")
            end
          else
            raise SignatureError.new(:invalid_keyring, "expected a JSON object or array")
          end
        end

        def self.key_from_entry(entry)
          if entry.is_a?(::String)
            return Key.from_pem(entry) if entry.strip.start_with?("-----BEGIN")

            raise SignatureError.new(:invalid_keyring, "key entry string must be a PEM key")
          end

          unless entry.is_a?(::Hash)
            raise SignatureError.new(:invalid_keyring, "key entry must be an object")
          end

          hash = entry.each_with_object({}) { |(k, v), out| out[k.to_s] = v }
          revoked = hash["revoked"] == true
          if hash["pem"]
            Key.from_pem(hash["pem"], kid: hash["kid"], revoked: revoked)
          elsif hash["kty"]
            Key.from_jwk(hash, revoked: revoked)
          else
            raise SignatureError.new(:invalid_keyring, "key entry needs a JWK or pem field")
          end
        end

        def find(kid)
          key = @keys.find { |candidate| candidate.kid == kid }
          unless key
            raise SignatureError.new(:unknown_key,
                                     "no key with kid #{kid.inspect} in the keyring")
          end
          if key.revoked?
            raise SignatureError.new(:revoked_key,
                                     "key #{kid.inspect} is revoked")
          end

          key
        end

        def to_jwk_set
          { "keys" => @keys.map(&:public_jwk) }
        end
      end

      # The detached signature envelope.
      class Envelope
        attr_reader :protected_header, :protected_b64, :signature

        def initialize(protected_header:, protected_b64:, signature:)
          @protected_header = protected_header
          @protected_b64 = protected_b64
          @signature = signature
          freeze
        end

        def self.parse(source)
          return source if source.is_a?(Envelope)

          tree = case source
                 when ::String
                   JSON.parse(source)
                 when ::Hash
                   source
                 else
                   raise SignatureError.new(
                     :malformed_envelope,
                     "expected a signature envelope object or JSON text",
                   )
                 end
          validate_tree!(tree)
          protected_b64 = tree["protected"]
          header = JSON.parse(Signature.b64url_decode(protected_b64))
          signature = Signature.b64url_decode(tree["signature"])
          new(protected_header: header, protected_b64: protected_b64, signature: signature)
        rescue JSON::ParserError
          raise SignatureError.new(:malformed_envelope, "signature envelope is not valid JSON")
        end

        def self.validate_tree!(tree)
          unless tree.is_a?(::Hash)
            raise SignatureError.new(:malformed_envelope, "envelope must be an object")
          end
          unless tree.keys.map(&:to_s).sort == ENVELOPE_KEYS.sort
            raise SignatureError.new(
              :malformed_envelope,
              "envelope must carry exactly: #{ENVELOPE_KEYS.join(', ')}",
            )
          end
          unless tree["lutaml_signature"] == ENVELOPE_VERSION
            raise SignatureError.new(:unsupported_version,
                                     "unsupported envelope version #{tree['lutaml_signature'].inspect}")
          end
          unless tree["protected"].is_a?(::String) && tree["signature"].is_a?(::String)
            raise SignatureError.new(:malformed_envelope,
                                     "protected and signature must be base64url strings")
          end
        end

        def to_h
          {
            "lutaml_signature" => ENVELOPE_VERSION,
            "protected" => protected_b64,
            "signature" => Signature.b64url_encode(signature),
          }
        end

        def to_json(*)
          JSON.generate(to_h)
        end
      end
    end
  end
end
