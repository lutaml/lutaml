# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require "lutaml/contract"
require "lutaml/contract/cli"
require "lutaml/model/lml"

# lutaml/lutaml#2101: canonical LML bundle digests, detached JWS
# signature envelopes with key rotation/revocation, and validation
# receipts tied to the exact model bundle, profile and input.
module ContractSignedSpec
  class Address < Lutaml::Model::Serializable
    attribute :city, :string, required: true
  end

  class Person < Lutaml::Model::Serializable
    attribute :name, :string, required: true
    attribute :age, :integer
    attribute :address, Address
  end

  class Other < Lutaml::Model::Serializable
    attribute :title, :string, required: true
  end
end

RSpec.describe "canonical signed bundles and validation receipts (#2101)" do
  let(:contract) { Lutaml::Contract }
  let(:signature) { Lutaml::Contract::Signature }
  let(:canonical) { Lutaml::Contract::Canonical }
  let(:bundle) { Lutaml::Model::Lml.export_bundle(ContractSignedSpec::Person) }
  let(:bundle_text) { bundle.to_json }

  def verify_error
    yield
    nil
  rescue Lutaml::Contract::Error => e
    e
  end

  describe "canonical serialization and digests" do
    it "produces JCS canonical JSON and a deterministic sha256 digest" do
      expect(canonical.json({ "b" => 1, "a" => "x" })).to eq('{"a":"x","b":1}')
      expect(canonical.digest({ "b" => 1, "a" => "x" }))
        .to eq("sha256:#{Digest::SHA256.hexdigest('{"a":"x","b":1}')}")
    end

    it "keeps the LML bundle canonical form and checksum stable across exports" do
      again = Lutaml::Model::Lml.export_bundle(ContractSignedSpec::Person)
      reordered = Lutaml::Model::Lml.export_bundle(
        [ContractSignedSpec::Person, ContractSignedSpec::Address],
      )
      reordered_again = Lutaml::Model::Lml.export_bundle(
        [ContractSignedSpec::Address, ContractSignedSpec::Person],
      )

      expect(again.canonical_json).to eq(bundle.canonical_json)
      expect(again.checksum).to eq(bundle.checksum)
      expect(reordered.checksum).to eq(reordered_again.checksum)
      expect(reordered.canonical_json).to eq(reordered_again.canonical_json)
      expect(reordered.roots).to eq(
        ["ContractSignedSpec::Address@default", "ContractSignedSpec::Person@default"],
      )
      expect(canonical.payload(bundle)).to have_attributes(
        canonicalization: "lutaml-lml-bundle-canonical-v1",
        type: "lml-bundle",
        sha256: "sha256:#{Digest::SHA256.hexdigest(bundle.canonical_json.b)}",
      )
    end

    it "names JCS for JSON data and octets for raw bytes" do
      expect(canonical.payload({ "a" => 1 })).to have_attributes(
        canonicalization: "rfc8785-jcs", type: "json",
      )
      expect(canonical.payload("raw bytes")).to have_attributes(
        canonicalization: "octets", type: "octets",
      )
    end

    it "refuses duplicate JSON keys and out-of-range canonical numbers" do
      expect { canonical.parse_json('{"a":1,"a":2}') }
        .to raise_error(Lutaml::Contract::Error, /I-JSON/)
      expect { canonical.json({ "n" => 2**60 }) }
        .to raise_error(Lutaml::Contract::Error, /canonical JSON/)
    end
  end

  describe "detached signature envelopes" do
    let(:ed_key) { signature::Key.generate("EdDSA") }
    let(:es_key) { signature::Key.generate("ES256") }

    it "signs and verifies an LML bundle with Ed25519 deterministically" do
      first = signature.sign(bundle, key: ed_key)
      second = signature.sign(bundle, key: ed_key)

      expect(first.to_h.keys).to eq(%w[lutaml_signature protected signature])
      expect(first.to_json).to eq(second.to_json)
      expect(first.protected_header).to include(
        "alg" => "EdDSA",
        "kid" => ed_key.kid,
        "typ" => "lutaml-signature+jws",
        "lutaml_sig" => 1,
        "payload_type" => "lml-bundle",
        "payload_canonicalization" => "lutaml-lml-bundle-canonical-v1",
        "payload_sha256" => canonical.payload(bundle).sha256,
      )
      verified = signature.verify!(bundle, first, keys: ed_key.public_jwk)
      expect(verified.to_h).to include(
        "verified" => true, "kid" => ed_key.kid, "alg" => "EdDSA",
        "payload_type" => "lml-bundle"
      )
      expect(verified.payload_sha256).to eq(canonical.payload(bundle).sha256)
    end

    it "signs and verifies with ES256 through a JWK keyring" do
      envelope = signature.sign(bundle, key: es_key)
      ring = signature::Keyring.from_json(
        JSON.generate({ "keys" => [es_key.public_jwk] }),
      )

      verified = signature.verify!(bundle, envelope.to_json, keys: ring)
      expect(verified.alg).to eq("ES256")
      expect(verified.kid).to eq(es_key.kid)
    end

    it "signs JSON contract artifacts and detects any tampering" do
      schema = contract.json_schema_hash(ContractSignedSpec::Person)
      envelope = signature.sign(schema, key: ed_key)
      expect(signature.verify!(schema, envelope, keys: ed_key.public_jwk).payload_type)
        .to eq("json")

      tampered = JSON.parse(JSON.generate(schema))
      tampered["$defs"]["ContractSignedSpec_Person"]["properties"]["name"]["type"] = ["integer"]
      expect(verify_error { signature.verify!(tampered, envelope, keys: ed_key.public_jwk) }.reason)
        .to eq(:payload_mismatch)

      reformatted = JSON.pretty_generate(schema)
      expect { signature.verify!(reformatted, envelope, keys: ed_key.public_jwk) }
        .to raise_error(Lutaml::Contract::SignatureError) do |error|
          expect(error.reason).to eq(:canonicalization_mismatch)
        end
    end

    it "refuses a canonicalization downgrade to raw octets" do
      envelope = signature.sign(bundle, key: ed_key)
      error = verify_error do
        signature.verify!(bundle.canonical_json, envelope, keys: ed_key.public_jwk)
      end
      expect(error.reason).to eq(:canonicalization_mismatch)
    end

    it "rejects a tampered signature and a tampered protected header" do
      envelope = signature.sign(bundle, key: ed_key)
      bytes = signature.b64url_decode(envelope.to_h["signature"]).dup
      bytes.setbyte(0, bytes.getbyte(0) ^ 1)
      bad = envelope.to_h.merge("signature" => signature.b64url_encode(bytes))
      error = verify_error { signature.verify!(bundle, bad, keys: ed_key.public_jwk) }
      expect(error).to be_a(Lutaml::Contract::SignatureError)
      expect(error.reason).to eq(:invalid_signature)

      header = envelope.protected_header.merge("payload_type" => "other")
      forged = signature::Envelope.new(
        protected_header: header,
        protected_b64: signature.b64url_encode(canonical.json(header)),
        signature: envelope.signature,
      )
      error = verify_error { signature.verify!(bundle, forged.to_h, keys: ed_key.public_jwk) }
      expect(error.reason).to eq(:canonicalization_mismatch)
    end

    it "rejects malformed envelopes and unknown header fields" do
      expect(verify_error { signature.verify!(bundle, { "lutaml_signature" => 2 }) }.reason)
        .to eq(:malformed_envelope)
      expect(verify_error { signature.verify!(bundle, "not json") }.reason)
        .to eq(:malformed_envelope)

      header = {
        "alg" => "EdDSA", "kid" => ed_key.kid, "typ" => "lutaml-signature+jws",
        "lutaml_sig" => 1, "payload_type" => "lml-bundle",
        "payload_canonicalization" => "lutaml-lml-bundle-canonical-v1",
        "payload_sha256" => canonical.payload(bundle).sha256, "crit" => ["exp"]
      }
      envelope = signature::Envelope.new(
        protected_header: header,
        protected_b64: signature.b64url_encode(canonical.json(header)),
        signature: "x",
      )
      error = verify_error { signature.verify!(bundle, envelope.to_h, keys: ed_key.public_jwk) }
      expect(error.reason).to eq(:malformed_envelope)
    end

    it "supports key rotation and revoked keys in a keyring" do
      rotated_key = signature::Key.generate("EdDSA")
      ring = signature::Keyring.from_json(
        JSON.generate({ "keys" => [ed_key.public_jwk, rotated_key.public_jwk] }),
      )
      old_envelope = signature.sign(bundle, key: ed_key)
      new_envelope = signature.sign(bundle, key: rotated_key)

      expect(signature.verify!(bundle, old_envelope, keys: ring).kid).to eq(ed_key.kid)
      expect(signature.verify!(bundle, new_envelope, keys: ring).kid).to eq(rotated_key.kid)

      revoked = signature::Keyring.from_json(
        JSON.generate({
                        "keys" => [
                          ed_key.public_jwk.merge("revoked" => true),
                          rotated_key.public_jwk,
                        ],
                      }),
      )
      expect(verify_error { signature.verify!(bundle, old_envelope, keys: revoked) }.reason)
        .to eq(:revoked_key)
      expect(signature.verify!(bundle, new_envelope, keys: revoked).kid)
        .to eq(rotated_key.kid)

      only_new = signature::Keyring.from_json(
        JSON.generate({ "keys" => [rotated_key.public_jwk] }),
      )
      expect(verify_error { signature.verify!(bundle, old_envelope, keys: only_new) }.reason)
        .to eq(:unknown_key)
    end

    it "accepts PEM keys and JWK private keys without embedding private material" do
      pkey = OpenSSL::PKey.generate_key("ED25519")
      private_pem = pkey.private_to_pem
      pem_key = signature::Key.from_pem(private_pem)
      envelope = signature.sign(bundle, key: private_pem)
      verified = signature.verify!(bundle, envelope, keys: pem_key.public_pem)
      expect(verified.kid).to eq(pem_key.kid)

      raw = OpenSSL::PKey.generate_key("ED25519")
      seed = raw.private_to_der.byteslice(-32, 32)
      jwk = {
        "kty" => "OKP", "crv" => "Ed25519",
        "x" => signature.b64url_encode(raw.public_to_der.byteslice(-32, 32)),
        "d" => signature.b64url_encode(seed)
      }
      private_key = signature::Key.from_jwk(jwk)
      expect(private_key.private?).to be(true)
      jwk_envelope = signature.sign(bundle, key: private_key)
      expect(signature.verify!(bundle, jwk_envelope, keys: private_key.public_jwk).kid)
        .to eq(private_key.kid)
      expect(private_key.inspect).not_to include("PRIVATE KEY", seed.unpack1("H*"))
    end

    it "refuses signing without a private key" do
      public_only = signature::Keyring.from_json(
        JSON.generate({ "keys" => [ed_key.public_jwk] }),
      )
      error = verify_error { signature.sign(bundle, key: public_only) }
      expect(error.reason).to eq(:not_a_private_key)
      error = verify_error { signature.sign(bundle) }
      expect(error.reason).to eq(:missing_key)
    end
  end

  describe "validation receipts" do
    let(:valid_input) { '{"name":"Ann","age":3,"address":{"city":"X"}}' }
    let(:invalid_input) { '{"age":3}' }

    it "issues a receipt tied to the model identity, profile and input" do
      receipt = contract.receipt(ContractSignedSpec::Person, input: valid_input)
      data = receipt.to_h

      expect(data).to include(
        "lutaml_receipt" => 1,
        "model" => {
          "checksum" => contract.identity(ContractSignedSpec::Person).model_checksum,
          "roots" => ["ContractSignedSpec::Person@default"],
          "root" => "ContractSignedSpec::Person@default",
          "contract_id" => contract.identity(ContractSignedSpec::Person).id,
        },
        "profile" => {
          "name" => "permissive",
          "encoding" => "ruby-native-v1",
          "generator" => "lutaml-contract/1",
        },
        "input" => {
          "sha256" => canonical.digest(JSON.parse(valid_input)),
          "canonicalization" => "rfc8785-jcs",
        },
        "validation" => { "result" => "valid", "errors" => [] },
      )
      expect(data["tools"]).to include(
        "lutaml" => Lutaml::Model::VERSION,
        "ruby" => RUBY_VERSION,
        "ruby_platform" => RUBY_PLATFORM,
        "generator" => "lutaml-contract/1",
      )
      expect(data["digest"]).to match(/\Asha256:\h{64}\z/)
      expect(receipt.valid?).to be(true)
    end

    it "records invalid results and errors deterministically" do
      receipt = contract.receipt(ContractSignedSpec::Person, input: invalid_input)
      expect(receipt.valid?).to be(false)
      expect(receipt.to_h.dig("validation", "result")).to eq("invalid")
      expect(receipt.to_h.dig("validation", "errors").map { |e| e["code"] })
        .to include("required_attribute_missing")
      expect(contract.receipt(ContractSignedSpec::Person, input: invalid_input).digest)
        .to eq(receipt.digest)
    end

    it "verifies a receipt against its bundle and input" do
      receipt = contract.receipt(ContractSignedSpec::Person, input: valid_input)
      verified = Lutaml::Contract::Receipt.verify!(
        receipt, bundle: bundle_text, input: valid_input
      )
      expect(verified.digest).to eq(receipt.digest)

      from_bundle = Lutaml::Contract::Receipt.issue_from_bundle(
        bundle_text, root: "Person", input: valid_input
      )
      expect(from_bundle.to_h).to eq(receipt.to_h)
      expect { Lutaml::Contract::Receipt.verify!(from_bundle, bundle: bundle_text, input: valid_input) }
        .not_to raise_error
    end

    it "rejects a receipt verified against another input or model" do
      receipt = contract.receipt(ContractSignedSpec::Person, input: valid_input)
      error = verify_error do
        Lutaml::Contract::Receipt.verify!(receipt, bundle: bundle_text, input: invalid_input)
      end
      expect(error.reason).to eq(:input_mismatch)

      other_bundle = Lutaml::Model::Lml.export_bundle(ContractSignedSpec::Other)
      error = verify_error do
        Lutaml::Contract::Receipt.verify!(receipt, bundle: other_bundle.to_json,
                                                   input: valid_input)
      end
      expect(error.reason).to eq(:model_mismatch)
    end

    it "rejects a tampered receipt body by digest and a forged digest by revalidation" do
      receipt = contract.receipt(ContractSignedSpec::Person, input: valid_input)
      tampered = Marshal.load(Marshal.dump(receipt.to_h))
      tampered["validation"] = { "result" => "invalid", "errors" => [] }
      error = verify_error { Lutaml::Contract::Receipt.verify!(tampered, input: valid_input) }
      expect(error.reason).to eq(:digest_mismatch)

      forged = Marshal.load(Marshal.dump(receipt.to_h))
      forged["validation"] = { "result" => "invalid", "errors" => [] }
      forged["digest"] = Lutaml::Contract::Receipt.body_digest(forged)
      error = verify_error do
        Lutaml::Contract::Receipt.verify!(forged, bundle: bundle_text, input: valid_input)
      end
      expect(error.reason).to eq(:validation_mismatch)
    end

    it "binds an optional complement digest" do
      complement = Lutaml::Model::Complement.new(format: :xml)
      complement.add_entry(
        Lutaml::Model::Complement::Entry.new(kind: :element, name: "extra", text: "x"),
      )
      receipt = contract.receipt(
        ContractSignedSpec::Person, input: valid_input, complement: complement
      )
      expect(receipt.to_h["complement"]).to include(
        "sha256" => a_string_starting_with("sha256:"),
        "canonicalization" => "rfc8785-jcs",
      )
      expect { Lutaml::Contract::Receipt.verify!(receipt, bundle: bundle_text, input: valid_input, complement: complement) }
        .not_to raise_error

      other = Lutaml::Model::Complement.new(format: :xml)
      error = verify_error do
        Lutaml::Contract::Receipt.verify!(receipt, bundle: bundle_text,
                                                   input: valid_input, complement: other)
      end
      expect(error.reason).to eq(:complement_mismatch)
    end

    it "signs receipts and requires keys to verify them" do
      key = signature::Key.generate("EdDSA")
      receipt = contract.receipt(ContractSignedSpec::Person, input: valid_input, key: key)

      expect(receipt.signed?).to be(true)
      expect(receipt.signature).to eq(receipt.to_h["signature"])
      expect { Lutaml::Contract::Receipt.verify!(receipt, bundle: bundle_text, input: valid_input, keys: key.public_jwk) }
        .not_to raise_error
      error = verify_error do
        Lutaml::Contract::Receipt.verify!(receipt, bundle: bundle_text, input: valid_input)
      end
      expect(error.reason).to eq(:missing_key)

      forged = Marshal.load(Marshal.dump(receipt.to_h))
      forged["signature"] = key.public_jwk # not a valid envelope
      expect { Lutaml::Contract::Receipt.verify!(forged, input: valid_input, keys: key.public_jwk) }
        .to raise_error(Lutaml::Contract::SignatureError)
    end
  end

  describe "CLI commands" do
    let(:directory) { Dir.mktmpdir("lutaml-contract-cli") }
    let(:model_file) { File.join(directory, "models.rb") }
    let(:bundle_file) { File.join(directory, "bundle.json") }

    before do
      File.write(model_file, <<~RUBY)
        require "lutaml/model"
        module ContractCliSpec
          class Item < Lutaml::Model::Serializable
            attribute :name, :string, required: true
            attribute :count, :integer
          end
          class Box < Lutaml::Model::Serializable
            attribute :items, Item, collection: true
          end
        end
      RUBY
    end

    after { FileUtils.remove_entry(directory) }

    def run_cli(*argv, env: {})
      out = StringIO.new
      err = StringIO.new
      previous = {}
      env.each do |key, value|
        previous[key] = ENV.fetch(key, nil)
        ENV[key] = value
      end
      code = Lutaml::Contract::Cli.new(out: out, err: err).run(argv)
      [code, out.string, err.string]
    ensure
      previous&.each { |key, value| ENV[key] = value }
    end

    def write_bundle
      bundle = Lutaml::Model::Lml.export_bundle(ContractCliSpec::Box)
      File.write(bundle_file, bundle.to_json)
      bundle
    end

    it "forwards contract options through the unified lutaml root command" do
      require "lutaml/cli"
      output_file = File.join(directory, "thor.schema.json")
      Lutaml::CLI.start(["export", "ContractCliSpec::Item", "--require", model_file, "--format", "json-schema", "--compact", "-o", output_file])
      schema = JSON.parse(File.read(output_file))
      expect(schema["$schema"]).to eq("https://json-schema.org/draft/2020-12/schema")
      expect(schema.dig("$defs", "ContractCliSpec_Item", "required")).to eq(["name"])
    end

    it "exports contracts through lutaml export" do
      code, out, err = run_cli(
        "export", "ContractCliSpec::Item", "--require", model_file,
        "--format", "json-schema", "--profile", "strict"
      )
      expect(code).to eq(0), err
      schema = JSON.parse(out)
      expect(schema["$schema"]).to eq("https://json-schema.org/draft/2020-12/schema")
      expect(schema.dig("$defs", "ContractCliSpec_Item", "additionalProperties")).to be(false)
      expect(schema.dig("$defs", "ContractCliSpec_Item", "required")).to eq(["name"])
      expect(schema["x-lutaml-contract"]["profile"]).to eq("strict")

      code, out, err = run_cli(
        "export", "ContractCliSpec::Item", "--require", model_file,
        "--format", "mcp", "--compact"
      )
      expect(code).to eq(0), err
      expect(JSON.parse(out)["tools"].first.dig("inputSchema", "x-lutaml-contract")).to be_a(Hash)
    end

    it "signs, verifies, detects tampering and uses environment keys" do
      write_bundle
      pkey = OpenSSL::PKey.generate_key("ED25519")
      key_file = File.join(directory, "key.pem")
      File.write(key_file, pkey.private_to_pem)
      key = signature::Key.from_pem(pkey.private_to_pem)
      keyring_file = File.join(directory, "keyring.json")
      File.write(keyring_file, JSON.generate({ "keys" => [key.public_jwk] }))
      sig_file = File.join(directory, "bundle.sig.json")

      code, _out, err = run_cli("sign", bundle_file, "--key", key_file, "-o", sig_file)
      expect(code).to eq(0), err
      envelope = JSON.parse(File.read(sig_file))
      expect(envelope).to include("lutaml_signature" => 1, "protected" => a_string_matching(/\A[A-Za-z0-9_-]+\z/))

      code, out, err = run_cli(
        "verify-bundle", bundle_file, "--signature", sig_file,
        "--keyring", keyring_file
      )
      expect(code).to eq(0), err
      expect(JSON.parse(out)).to include("verified" => true, "kid" => key.kid)

      tampered_file = File.join(directory, "tampered.json")
      parsed = JSON.parse(File.read(bundle_file))
      parsed["models"]["ContractCliSpec::Box@default"]["attributes"].first["name"] = "renamed"
      File.write(tampered_file, JSON.generate(parsed))
      code, out, err = run_cli(
        "verify-bundle", tampered_file, "--signature", sig_file,
        "--keyring", keyring_file
      )
      expect(code).to eq(1)
      expect(out).to eq("")
      expect(err).to include("payload_mismatch")

      env_sig = File.join(directory, "env.sig.json")
      code, _out, err = run_cli(
        "sign", bundle_file, "-o", env_sig,
        env: { "LUTAML_SIGNING_KEY" => key_file }
      )
      expect(code).to eq(0), err
      code, _out, err = run_cli(
        "verify-bundle", bundle_file, "--signature", env_sig,
        env: { "LUTAML_KEYRING" => keyring_file }
      )
      expect(code).to eq(0), err
    end

    it "issues and verifies receipts through the CLI" do
      input_file = File.join(directory, "input.json")
      File.write(input_file, '{"items":[{"name":"x"}]}')
      invalid_file = File.join(directory, "invalid.json")
      File.write(invalid_file, '{"items":[{"count":1}]}')
      receipt_file = File.join(directory, "receipt.json")

      code, _out, err = run_cli(
        "receipt", "ContractCliSpec::Box", "--require", model_file,
        "--input", input_file, "-o", receipt_file
      )
      expect(code).to eq(0), err
      receipt = JSON.parse(File.read(receipt_file))
      expect(receipt.dig("validation", "result")).to eq("valid")

      write_bundle
      code, out, err = run_cli(
        "verify-receipt", receipt_file, "--input", input_file,
        "--bundle", bundle_file
      )
      expect(code).to eq(0), err
      expect(JSON.parse(out)).to include("verified" => true)

      code, _out, err = run_cli(
        "contract", "validate", "ContractCliSpec::Box", "--require", model_file,
        "--input", invalid_file, "-o", File.join(directory, "invalid-receipt.json")
      )
      expect(code).to eq(1)
      expect(err).to eq("")
      invalid_receipt = JSON.parse(File.read(File.join(directory, "invalid-receipt.json")))
      expect(invalid_receipt.dig("validation", "result")).to eq("invalid")

      code, out, err = run_cli(
        "verify-receipt", receipt_file, "--input", invalid_file
      )
      expect(code).to eq(1)
      expect(out).to eq("")
      expect(err).to include("input_mismatch")
    end

    it "imports contracts and diffs breaking changes through lutaml contract" do
      schema_file = File.join(directory, "item.schema.json")
      code, out, err = run_cli(
        "export", "ContractCliSpec::Item", "--require", model_file
      )
      expect(code).to eq(0), err
      File.write(schema_file, out)
      lml_file = File.join(directory, "item.lml")
      report_file = File.join(directory, "report.json")

      code, stdout, err = run_cli(
        "contract", "import", schema_file, "-o", lml_file,
        "--report", report_file
      )
      expect(code).to eq(0), err
      expect(stdout).to eq("")
      lml = File.read(lml_file)
      expect(lml).to include("class ContractCliSpecItem {")
      expect(lml).to include("attribute name {")
      expect(lml).to include("cardinality 1")
      report = JSON.parse(File.read(report_file))
      expect(report["models"]).to eq(["ContractCliSpecItem"])
      expect(report.dig("report", "lossy")).to be(true)

      old_schema = File.join(directory, "old.json")
      new_schema = File.join(directory, "new.json")
      File.write(old_schema, JSON.generate({
                                             "$schema" => "https://json-schema.org/draft/2020-12/schema",
                                             "$defs" => {
                                               "Item" => {
                                                 "type" => "object",
                                                 "additionalProperties" => true,
                                                 "required" => ["name"],
                                                 "properties" => {
                                                   "name" => { "type" => "string" },
                                                   "count" => { "type" => "integer" },
                                                 },
                                               },
                                             },
                                           }))
      File.write(new_schema, JSON.generate({
                                             "$schema" => "https://json-schema.org/draft/2020-12/schema",
                                             "$defs" => {
                                               "Item" => {
                                                 "type" => "object",
                                                 "additionalProperties" => true,
                                                 "required" => %w[name extra],
                                                 "properties" => {
                                                   "name" => { "type" => "string" },
                                                   "count" => { "type" => "string" },
                                                   "extra" => { "type" => "string" },
                                                 },
                                               },
                                             },
                                           }))

      code, out, err = run_cli("contract", "diff", old_schema, new_schema)
      expect(code).to eq(1)
      expect(err).to eq("")
      diff = JSON.parse(out)
      expect(diff["breaking"]).to be(true)
      expect(diff["changes"].map { |change| change["change"] })
        .to include("type_changed", "required_property_added")
    end
  end
end
