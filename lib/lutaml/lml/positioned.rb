# frozen_string_literal: true

module Lutaml
  module Lml
    # Non-serialized source metadata carried by parsed entities. These
    # accessors are deliberately not lutaml attributes: positions
    # and the source path are diagnostics metadata, not document data,
    # and must not appear in to_hash/YAML/JSON output.
    module Positioned
      attr_accessor :source_position, :source_path

      # Positions of reference captures on the source node (type names,
      # mapping targets, namespace references, ...), keyed by capture
      # name and stored as SourcePosition. Non-serialized like
      # source_position.
      def reference_positions
        @reference_positions ||= {}
      end

      def reference_position(key)
        reference_positions[key.to_sym]
      end
    end
  end
end
