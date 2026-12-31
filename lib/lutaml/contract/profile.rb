# frozen_string_literal: true

module Lutaml
  module Contract
    # The contract profile selects two independent axes of the emitted
    # JSON contract:
    #
    # * +name+ — object closure. +strict+ sets additionalProperties: false
    #   on every object definition (an agent-facing closed contract);
    #   +permissive+ sets additionalProperties: true (matching the LutaML
    #   runtime, which ignores undeclared JSON keys).
    # * +encoding+ — number spelling. +ruby-native-v1+ emits JSON numbers
    #   for integer, decimal and float attributes (the existing
    #   Serializable#to_json wire form). +portable-exact-json-v1+ emits
    #   exact-value strings with the patterns of Lml.portable_json
    #   (integers, decimals and floats never pass through IEEE-754).
    #
    # Requiredness, enum membership, patterns and bounds follow the LutaML
    # declaration in both profiles.
    class Profile
      NAMES = %w[strict permissive].freeze
      ENCODINGS = %w[ruby-native-v1 portable-exact-json-v1].freeze
      ENCODING_ALIASES = {
        "native" => "ruby-native-v1",
        "ruby_native" => "ruby-native-v1",
        "ruby_native_v1" => "ruby-native-v1",
        "ruby-native" => "ruby-native-v1",
        "ruby-native-v1" => "ruby-native-v1",
        "portable" => "portable-exact-json-v1",
        "portable_exact" => "portable-exact-json-v1",
        "portable-exact" => "portable-exact-json-v1",
        "portable-exact-json-v1" => "portable-exact-json-v1",
      }.freeze

      attr_reader :name, :encoding

      def initialize(name:, encoding:)
        @name = normalize(name, NAMES, "profile")
        @encoding = normalize_encoding(encoding)
        freeze
      end

      def self.fetch(name = :permissive, encoding = :ruby_native)
        new(name: name, encoding: encoding)
      end

      def strict?
        name == "strict"
      end

      def permissive?
        name == "permissive"
      end

      def portable?
        encoding == "portable-exact-json-v1"
      end

      def to_h
        { "name" => name, "encoding" => encoding }
      end

      def ==(other)
        other.is_a?(Profile) && other.name == name && other.encoding == encoding
      end
      alias eql? ==

      def hash
        [name, encoding].hash
      end

      private

      def normalize(value, allowed, kind)
        text = value.to_s
        return text if allowed.include?(text)

        raise ProfileError,
              "unknown contract #{kind} #{value.inspect}; expected one of: " \
              "#{allowed.join(', ')}"
      end

      def normalize_encoding(value)
        text = ENCODING_ALIASES.fetch(value.to_s, value.to_s)
        return text if ENCODINGS.include?(text)

        raise ProfileError,
              "unknown contract encoding #{value.inspect}; expected one of: " \
              "#{ENCODINGS.join(', ')}"
      end
    end
  end
end
