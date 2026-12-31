# frozen_string_literal: true

require "json"

module Lutaml
  module Contract
    # A validation receipt binds one validation outcome to the exact model
    # and input it was produced against (lutaml/lutaml#2101).
    #
    # The receipt records the model identity (checksum, roots, exact
    # validation root, contract id), the validation profile and encoding,
    # the input digest and canonicalization, the validation result and
    # errors, an optional complement digest, and the tool/runtime
    # versions. Its own digest covers those fields; an optional detached
    # signature covers the whole digest-bearing body.
    class Receipt
      VERSION = 1
      BODY_KEYS = %w[lutaml_receipt model profile input validation
                     complement tools].freeze
      DIGEST_INPUT_KEYS = BODY_KEYS

      attr_reader :to_h

      def initialize(data)
        @data = data
        @to_h = data
        freeze
      end

      # --- issuance ------------------------------------------------------

      # Validate +input+ against model classes and return a receipt.
      def self.issue(roots, input:, root: nil, profile: :permissive,
                     encoding: :ruby_native, complement: nil, register: nil,
                     key: nil, kid: nil)
        classes = Source.roots(roots, root: root)
        root_class = single_root(classes)
        prof = Profile.fetch(profile, encoding)
        identity = Identity.build(classes, profile: prof, register: register)
        root_id = "#{root_class.name}@#{Source.register_for(root_class, register)}"
        input_desc, validation = validate_document(root_class, input)
        data = build_receipt(
          identity: identity,
          root_id: root_id,
          profile: prof,
          input: input_desc,
          validation: validation,
          complement: complement,
        )
        sign_if_requested(data, key, kid)
      end

      # Validate +input+ against a serialized LML bundle.
      def self.issue_from_bundle(bundle_source, input:, root: nil,
                                 profile: :permissive, encoding: :ruby_native,
                                 complement: nil, type_bindings: {},
                                 key: nil, kid: nil)
        bundle = Lutaml::Model::Lml::Importer.bundle(bundle_source)
        prof = Profile.fetch(profile, encoding)
        root_id = resolve_bundle_root(bundle, root)
        input_desc, validation, identity = Source.with_materialized(
          bundle, type_bindings: type_bindings
        ) do |classes|
          root_ids = bundle.roots
          root_classes = root_ids.map { |id| classes.fetch(id) }
          computed = Identity.build(root_classes, profile: prof, roots: root_ids)
          parsed_input, parsed_validation = validate_document(
            classes.fetch(root_id), input
          )
          [parsed_input, parsed_validation, computed]
        end
        data = build_receipt(
          identity: identity,
          root_id: root_id,
          profile: prof,
          input: input_desc,
          validation: validation,
          complement: complement,
        )
        sign_if_requested(data, key, kid)
      end

      def self.single_root(classes)
        return classes.first if classes.size == 1

        raise ArgumentError,
              "a validation receipt validates one root model; got #{classes.size}"
      end

      def self.resolve_bundle_root(bundle, root)
        return bundle.roots.first if root.nil? && bundle.roots.size == 1

        if root.nil?
          raise ArgumentError,
                "specify --root; bundle roots: #{bundle.roots.join(', ')}"
        end

        name = root.to_s
        id = bundle.roots.find do |candidate|
          candidate == name ||
            candidate.split("@").first == name ||
            candidate.split("@").first.split("::").last == name
        end
        return id if id

        raise ArgumentError,
              "unknown bundle root #{root.inspect}; candidates: " \
              "#{bundle.roots.join(', ')}"
      end

      def self.build_receipt(identity:, root_id:, profile:, input:,
                             validation:, complement:)
        data = {
          "lutaml_receipt" => VERSION,
          "model" => {
            "checksum" => identity.model_checksum,
            "roots" => identity.roots,
            "root" => root_id,
            "contract_id" => identity.id,
          },
          "profile" => {
            "name" => profile.name,
            "encoding" => profile.encoding,
            "generator" => identity.generator,
          },
          "input" => input,
          "validation" => validation,
          "complement" => complement.nil? ? nil : complement_descriptor(complement),
          "tools" => tool_versions,
        }.compact
        data["digest"] = body_digest(data)
        data
      end

      def self.tool_versions
        {
          "lutaml" => Lutaml::Model::VERSION,
          "ruby" => RUBY_VERSION,
          "ruby_platform" => RUBY_PLATFORM,
          "generator" => Lutaml::Contract::GENERATOR,
        }
      end

      def self.sign_if_requested(data, key, kid)
        return new(data) if key.nil?

        envelope = Signature.sign(Canonical.payload(data, type: "lutaml-receipt"),
                                  key: key, kid: kid)
        new(data.merge("signature" => envelope.to_h))
      end

      def self.body_digest(data)
        Canonical.digest(
          DIGEST_INPUT_KEYS.each_with_object({}) do |key, out|
            out[key] = data[key] if data.key?(key)
          end,
        )
      end

      # --- validation ----------------------------------------------------

      INVALID_INPUT = Object.new.freeze
      private_constant :INVALID_INPUT

      # Returns [input_descriptor, validation_hash].
      def self.validate_document(root_class, input)
        tree, descriptor, parse_error = parse_input(input)
        if tree.equal?(INVALID_INPUT)
          return [
            descriptor,
            {
              "result" => "invalid",
              "errors" => [
                { "code" => "invalid_json", "message" => parse_error.to_s },
              ],
            },
          ]
        end

        [descriptor, run_validation(root_class, tree)]
      end

      def self.parse_input(input)
        case input
        when ::Hash, ::Array
          tree = neutral_json(input)
          [tree, { "sha256" => Canonical.digest(tree),
                   "canonicalization" => Canonical::JCS }, nil]
        when ::String
          tree = Canonical.parse_json(input)
          [tree, { "sha256" => Canonical.digest(tree),
                   "canonicalization" => Canonical::JCS }, nil]
        else
          raise ArgumentError,
                "validation input must be a JSON String, Hash or Array; got #{input.class}"
        end
      rescue Error, JSON::JSONError => e
        [INVALID_INPUT,
         { "sha256" => Canonical.digest_bytes(input.to_s.b),
           "canonicalization" => Canonical::OCTETS },
         e.message]
      end

      def self.neutral_json(value)
        JSON.parse(JSON.generate(value))
      rescue JSON::GeneratorError => e
        raise ArgumentError, "input is not JSON data: #{e.message}"
      end

      def self.run_validation(root_class, tree)
        instance = root_class.from_json(JSON.generate(tree))
        errors = instance.validate
        entries = Array(errors).map { |error| error_entry(error) }
          .sort_by { |entry| [entry["code"], entry["message"]] }
        {
          "result" => entries.empty? ? "valid" : "invalid",
          "errors" => entries,
        }
      rescue StandardError => e
        {
          "result" => "invalid",
          "errors" => [
            { "code" => "construction_failed", "message" => e.message.to_s },
          ],
        }
      end

      def self.error_entry(error)
        {
          "code" => error_code(error),
          "message" => error.message.to_s,
        }
      end

      def self.error_code(error)
        name = error.class.name.to_s.split("::").last
        name.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.delete_suffix("_error")
      end

      # --- verification --------------------------------------------------

      # Verify a receipt against the supplied bundle, input and
      # complement. Raises ReceiptError (or SignatureError for a bad
      # signature) on any mismatch; returns the verified Receipt.
      def self.verify!(receipt, bundle: nil, input: nil, complement: nil,
                       keys: nil, revalidate: true, type_bindings: {})
        subject = parse(receipt)
        data = subject.to_h
        validate_shape!(data)
        verify_digest!(data)
        profile = verify_profile!(data)
        verify_identity_fields!(data, profile)
        verify_input!(data, input)
        verify_complement!(data, complement)
        verify_bundle!(data, profile, bundle, input, revalidate, type_bindings)
        verify_signature!(data, keys)
        subject
      end

      def self.parse(source)
        case source
        when Receipt then source
        when ::String then new(parse_json(source))
        when ::Hash then new(deep_stringify(source))
        else
          raise ReceiptError.new(:invalid_receipt,
                                 "expected a receipt object or JSON text")
        end
      end

      def self.parse_json(text)
        JSON.parse(text)
      rescue JSON::ParserError
        raise ReceiptError.new(:invalid_receipt, "receipt is not valid JSON")
      end

      def self.deep_stringify(value)
        case value
        when ::Hash
          value.each_with_object({}) { |(k, v), out| out[k.to_s] = deep_stringify(v) }
        when ::Array then value.map { |item| deep_stringify(item) }
        else value
        end
      end

      def self.validate_shape!(data)
        unless data.is_a?(::Hash)
          raise ReceiptError.new(:invalid_receipt, "receipt must be an object")
        end
        unless data["lutaml_receipt"] == VERSION
          raise ReceiptError.new(
            :unsupported_version,
            "unsupported receipt version #{data['lutaml_receipt'].inspect}",
          )
        end
        unknown = data.keys - (BODY_KEYS + ["digest", "signature"])
        unless unknown.empty?
          raise ReceiptError.new(:invalid_receipt,
                                 "unknown receipt field(s): #{unknown.sort.join(', ')}")
        end
        %w[model profile input validation tools digest].each do |field|
          unless data.key?(field)
            raise ReceiptError.new(:invalid_receipt, "missing #{field}",
                                   location: "/#{field}")
          end
        end
        unless data["model"].is_a?(::Hash) && data["profile"].is_a?(::Hash) &&
            data["input"].is_a?(::Hash) && data["validation"].is_a?(::Hash)
          raise ReceiptError.new(:invalid_receipt,
                                 "model, profile, input and validation must be objects")
        end
      end

      def self.verify_digest!(data)
        expected = body_digest(data)
        return if data["digest"] == expected

        raise ReceiptError.new(
          :digest_mismatch,
          "receipt digest #{data['digest']} does not match its body " \
          "(#{expected})",
          location: "/digest",
        )
      end

      def self.verify_profile!(data)
        name = data.dig("profile", "name")
        encoding = data.dig("profile", "encoding")
        Profile.fetch(name, encoding)
      rescue ProfileError
        raise ReceiptError.new(:profile_mismatch,
                               "receipt profile #{name.inspect}/#{encoding.inspect} is invalid",
                               location: "/profile")
      end

      def self.verify_identity_fields!(data, profile)
        model = data["model"]
        unless model["checksum"].is_a?(::String) &&
            model["checksum"].match?(/\Asha256:[0-9a-f]{64}\z/)
          raise ReceiptError.new(:invalid_receipt, "model checksum is not a sha256 digest",
                                 location: "/model/checksum")
        end
        unless model["roots"].is_a?(::Array) && model["roots"].all?(::String)
          raise ReceiptError.new(:invalid_receipt, "model roots must be strings",
                                 location: "/model/roots")
        end
        unless model["roots"].include?(model["root"])
          raise ReceiptError.new(:invalid_receipt,
                                 "model root #{model['root'].inspect} is not in roots",
                                 location: "/model/root")
        end
        generator = data.dig("profile", "generator")
        unless generator.is_a?(::String) && !generator.empty?
          raise ReceiptError.new(:invalid_receipt, "profile generator is missing",
                                 location: "/profile/generator")
        end
        identity = Identity.new(
          model_checksum: model["checksum"],
          profile: profile,
          generator: generator,
          roots: model["roots"],
        )
        return if identity.id == model["contract_id"]

        raise ReceiptError.new(
          :contract_id_mismatch,
          "contract_id #{model['contract_id']} does not match the model " \
          "identity (#{identity.id})",
          location: "/model/contract_id",
        )
      end

      def self.verify_bundle!(data, profile, bundle, input, revalidate,
                              type_bindings)
        return if bundle.nil?

        verified = Lutaml::Model::Lml::Importer.bundle(bundle)
        model = data["model"]
        unless verified.roots == model["roots"]
          raise ReceiptError.new(
            :model_mismatch,
            "receipt roots #{model['roots'].inspect} do not match bundle " \
            "roots #{verified.roots.inspect}",
            location: "/model/roots",
          )
        end
        root_id = model["root"]
        unless verified.roots.include?(root_id)
          raise ReceiptError.new(:model_mismatch,
                                 "receipt root #{root_id.inspect} is not a bundle root",
                                 location: "/model/root")
        end
        tree, descriptor, = input.nil? ? [nil, nil, nil] : parse_input(input)
        if input && descriptor != data["input"]
          raise ReceiptError.new(:input_mismatch,
                                 "input digest does not match the receipt",
                                 location: "/input")
        end

        Source.with_materialized(verified, type_bindings: type_bindings) do |classes|
          root_ids = verified.roots
          actual_identity = Identity.build(
            root_ids.map { |id| classes.fetch(id) },
            profile: profile, roots: root_ids,
          )
          verify_bundle_identity!(model, actual_identity)
          next unless input && revalidate && !tree.equal?(INVALID_INPUT)

          actual = run_validation(classes.fetch(root_id), tree)
          next if actual == data["validation"]

          raise ReceiptError.new(
            :validation_mismatch,
            "re-validation against the bundle produced #{actual['result']} " \
            "(#{actual['errors'].size} error(s)) instead of " \
            "#{data.dig('validation', 'result')}",
            location: "/validation",
          )
        end
      end

      def self.verify_bundle_identity!(model, actual_identity)
        unless actual_identity.model_checksum == model["checksum"]
          raise ReceiptError.new(
            :model_mismatch,
            "receipt model checksum #{model['checksum']} does not match the " \
            "bundle model checksum #{actual_identity.model_checksum}",
            location: "/model/checksum",
          )
        end
        return if actual_identity.id == model["contract_id"]

        raise ReceiptError.new(
          :contract_id_mismatch,
          "receipt contract_id #{model['contract_id']} does not match the " \
          "bundle identity (#{actual_identity.id})",
          location: "/model/contract_id",
        )
      end

      def self.verify_input!(data, input)
        return if input.nil?

        _tree, descriptor, = parse_input(input)
        return if descriptor == data["input"]

        raise ReceiptError.new(
          :input_mismatch,
          "receipt input #{data['input'].inspect} does not match input " \
          "#{descriptor.inspect}",
          location: "/input",
        )
      end

      def self.verify_complement!(data, complement)
        expected = data["complement"]
        return if expected.nil? && complement.nil?

        actual = complement.nil? ? nil : complement_descriptor(complement)
        return if actual == expected

        raise ReceiptError.new(
          :complement_mismatch,
          "receipt complement #{expected.inspect} does not match " \
          "#{actual.inspect}",
          location: "/complement",
        )
      end

      def self.complement_descriptor(complement)
        tree = if defined?(::Lutaml::Model::Complement) &&
            complement.is_a?(::Lutaml::Model::Complement)
                 neutral_json(complement.to_h)
               elsif complement.is_a?(::Hash)
                 neutral_json(complement)
               else
                 raise ArgumentError,
                       "complement must be a Lutaml::Model::Complement or JSON data"
               end
        { "sha256" => Canonical.digest(tree), "canonicalization" => Canonical::JCS }
      end

      def self.verify_signature!(data, keys)
        signature = data["signature"]
        return if signature.nil? && keys.nil?

        if signature.nil?
          raise ReceiptError.new(:unsigned_receipt,
                                 "verification keys were supplied but the receipt is unsigned")
        end
        if keys.nil?
          raise ReceiptError.new(:missing_key,
                                 "receipt is signed; supply verification keys")
        end

        unsigned = data.except("signature")
        Signature.verify!(Canonical.payload(unsigned, type: "lutaml-receipt"),
                          signature, keys: keys)
      end

      # --- instance helpers ---------------------------------------------

      def digest
        @data["digest"]
      end

      def signed?
        @data.key?("signature")
      end

      def signature
        @data["signature"]
      end

      def valid?
        @data.dig("validation", "result") == "valid"
      end

      def model_checksum
        @data.dig("model", "checksum")
      end

      def to_json(*)
        JSON.generate(@data)
      end
    end
  end
end
