# frozen_string_literal: true

require "parsanol"

module Lutaml
  module Lml
    # Converts the bundled extension's JSON LML shape tree into the
    # Parsanol tree the Ruby Transform consumes (lutaml/lutaml#2139).
    #
    # The native parser (`Lutaml::Native.parse_lml`) returns the same
    # capture structure as the Parsanol parser with two wire differences:
    # object keys are strings, and each source leaf is a
    # `{"value", "line", "column", "offset", "length"}` record rather
    # than a `Parsanol::Slice`. This module restores the Ruby shape —
    # symbol capture keys and Slice leaves rooted at the original source —
    # so source positions (line/column/offset/length) survive the native
    # lane unchanged.
    module NativeParse
      # The fields of a native source leaf (parsanol's `InputRef` wire).
      SLICE_FIELDS = %w[value line column offset length].freeze

      module_function

      # The native tree converted for `Transform`, or nil when the native
      # lane is unavailable (extension without the `grammar` feature, a
      # non-main Ractor, or `Config.native_kv_lane = :ruby`). Native parse
      # failures raise `Lutaml::Native::ParseError` / `ArtifactError`; the
      # caller falls back to the Parsanol lane so the Ruby exception class
      # and diagnostic stay authoritative.
      def tree(source, artifact_path: Grammar::ARTIFACT_PATH,
               entry: Grammar::ENTRY)
        native = Lutaml::Native.native_parse_lml(source, artifact_path, entry)
        return nil if native.equal?(Lutaml::Native::NOT_HANDLED)

        convert(native, source)
      end

      def convert(node, source)
        case node
        when ::Hash
          slice = slice_from(node, source)
          return slice if slice

          node.each_with_object({}) do |(key, value), out|
            out[key.to_sym] = convert(value, source)
          end
        when ::Array
          node.map { |item| convert(item, source) }
        else
          node
        end
      end

      # A native source leaf: exactly the `InputRef` wire fields, with a
      # String value and an Integer offset.
      def slice_from(node, source)
        return nil unless node.size == SLICE_FIELDS.size
        return nil unless SLICE_FIELDS.all? { |field| node.key?(field) }

        value = node["value"]
        offset = node["offset"]
        return nil unless value.is_a?(::String) && offset.is_a?(::Integer)

        Parsanol::Slice.new(offset, value, source)
      end
    end
  end
end
