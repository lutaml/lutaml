# frozen_string_literal: true

require "lutaml/model"

module Lutaml
  module Store
    module Protocol
      # One ordered record of the store protocol journal. Its wire form is
      # a JSON object whose keys are declared in wire order: seq, key,
      # digest, op, generation.
      #
      #   put         a value was stored under `key`; digest is its
      #               canonical digest.
      #   delete      a tombstone: `key` was deleted.
      #   generation  a generation marker: the epoch is now `generation`.
      class JournalEntry
        include Lutaml::Model::Serialize

        OPS = %w[put delete generation].freeze

        attribute :seq, :integer
        attribute :key, :string
        attribute :digest, :string
        attribute :op, :string
        attribute :generation, :integer

        def put?
          op == "put"
        end

        def delete?
          op == "delete"
        end

        def generation_marker?
          op == "generation"
        end
      end
    end
  end
end
