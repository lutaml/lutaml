# frozen_string_literal: true

module Lutaml
  module Contract
    # The versioned identity a contract consumer binds to: the model
    # checksum, the profile (name and encoding), the generator version,
    # and the model roots the checksum covers.
    #
    # +id+ is the SHA-256 digest of the RFC 8785 canonical identity, so
    # any change to the model, profile or generator produces a new id.
    class Identity
      FORMAT = "lutaml-contract-identity-1"

      attr_reader :model_checksum, :profile, :generator, :roots

      def initialize(model_checksum:, profile:, generator: Lutaml::Contract::GENERATOR,
                     roots: nil)
        @model_checksum = model_checksum
        @profile = profile
        @generator = generator
        @roots = roots.nil? ? nil : Array(roots).map(&:to_s).freeze
        freeze
      end

      def self.build(classes, profile:, generator: Lutaml::Contract::GENERATOR,
                     register: nil, roots: nil)
        classes = Array(classes)
        resolved_roots = roots || classes.map do |klass|
          "#{klass.name}@#{Source.register_for(klass, register)}"
        end.uniq.sort
        new(model_checksum: JsonSchema.fingerprint(classes, register: register),
            profile: profile, generator: generator, roots: resolved_roots)
      end

      def to_h
        {
          "format" => FORMAT,
          "model_checksum" => model_checksum,
          "profile" => profile.name,
          "encoding" => profile.encoding,
          "generator" => generator,
          "roots" => roots,
        }.compact
      end

      # The versioned contract id: sha256 over the canonical identity.
      def id
        Canonical.digest(to_h)
      end

      # The annotation embedded in generated artifacts (JSON Schema
      # keyword, MCP _meta, ODCS customProperties).
      def to_annotation
        to_h.merge("id" => id)
      end

      def ==(other)
        other.is_a?(Identity) && other.to_h == to_h
      end
      alias eql? ==

      def hash
        to_h.hash
      end
    end
  end
end
