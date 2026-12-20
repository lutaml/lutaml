# frozen_string_literal: true

module Lutaml
  module Store
    module Protocol
      # The stamp a put records: the value's canonical digest and the key's
      # revision number (1-based, incremented on every put or delete for
      # that key).
      class Revision
        attr_reader :digest, :revision

        def initialize(digest:, revision:)
          @digest = digest
          @revision = revision
        end

        def ==(other)
          other.is_a?(Revision) &&
            digest == other.digest &&
            revision == other.revision
        end
        alias eql? ==

        def hash
          [digest, revision].hash
        end

        def to_s
          "#{digest}@#{revision}"
        end
      end
    end
  end
end
