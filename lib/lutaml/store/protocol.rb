# frozen_string_literal: true

require "digest"
require "lutaml/model"

module Lutaml
  module Store
    # The store protocol (lutaml/lutaml-store#35): revision stamps,
    # conditional operations, tombstones, generation epochs and the
    # journal wire format shared by the local store and any remote adapter.
    #
    # A journal is NDJSON: one JSON object per line, with its keys in this
    # order:
    #
    #   {"seq":1,"key":"RFC 8446","digest":"sha256:…","op":"put","generation":1}
    #
    # * seq — 1-based, strictly increasing; the record's position.
    # * key — the record key; null on a generation marker.
    # * digest — "sha256:<hex>" of the value's canonical serialization;
    #   null on a tombstone or a generation marker.
    # * op — put | delete | generation.
    # * generation — the epoch the record belongs to.
    #
    # A digest is "sha256:<hex>" over the canonical serialization: the
    # value's bytes for a String, a sorted-key JSON document for a Hash,
    # Array or LutaML model (its to_hash), and to_s otherwise. The digest
    # is computed by the caller's basis where the consumer supplies one
    # (Protocol::Store.new(digest: ...)); the protocol itself only carries
    # the opaque token.
    module Protocol
      WIRE_VERSION = 1

      autoload :Journal, "lutaml/store/protocol/journal"
      autoload :JournalEntry, "lutaml/store/protocol/journal_entry"
      autoload :RemoteAdapter, "lutaml/store/protocol/remote_adapter"
      autoload :Revision, "lutaml/store/protocol/revision"
      autoload :Store, "lutaml/store/protocol/store"

      # Raised by put_if_unchanged when the stored digest is not the one
      # the caller expected (HTTP 412 Precondition Failed on the wire).
      class ConflictError < Error; end

      class << self
        # The canonical digest of a value.
        #
        # @param value [Object]
        # @return [String] "sha256:<hex>"
        def digest(value)
          "sha256:#{::Digest::SHA256.hexdigest(canonical_bytes(value))}"
        end

        # The canonical serialization whose digest is the value's stamp.
        #
        # @param value [Object]
        # @return [String]
        def canonical_bytes(value)
          case value
          when nil then ""
          when String then value.b
          when Hash, Array then JSON.generate(canonicalize(value))
          else
            if value.is_a?(Lutaml::Model::Serialize)
              JSON.generate(canonicalize(value.to_hash))
            else
              value.to_s
            end
          end
        end

        # Deep-sorts the keys of a hash so equal values serialize the same
        # bytes whatever order they were built in.
        #
        # @param node [Object]
        # @return [Object]
        def canonicalize(node)
          case node
          when Hash
            node.keys.sort_by(&:to_s).to_h do |key|
              [key.to_s, canonicalize(node[key])]
            end
          when Array
            node.map { |item| canonicalize(item) }
          else
            node
          end
        end
      end
    end
  end
end
