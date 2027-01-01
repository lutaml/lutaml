# frozen_string_literal: true

require "parsanol"

module Lutaml
  module Lml
    # Converts the raw parsanol tree into the processed hash, retaining
    # source positions as non-serialized metadata.
    class Transform < Parsanol::Transform
      VISIBILITY_MAP = {
        "-" => "private",
        "#" => "protected",
        "~" => "package",
      }.freeze

      rule(visibility_modifier: simple(:visibility_value)) do
        VISIBILITY_MAP.fetch(visibility_value.to_s, "public")
      end
      # An empty `until` capture is an empty sequence, not an empty
      # string: `""` parses the dq_string body as [] (parsanol
      # repetition semantics). A present, zero-length string value is
      # distinct from an absent one (RS 3001 §String values); only the
      # :string capture is normalized, other empty sequences stay [].
      rule(string: sequence(:empty_string)) { { string: "" } }

      # RS 3001 §String values: the only two escapes are backslash-quote
      # and backslash-backslash (the grammar rejects every other
      # backslash), so unescaping is removing the backslash before
      # those two characters.
      rule(string: simple(:escaped)) { { string: Lutaml::Lml::Transform.unescape(escaped.to_s) } }

      # Rule blocks evaluate in a Parsanol::Context, so this helper is
      # a class method the block reaches through the class.
      # @param body [String] raw string body as captured between quotes
      # @return [String] the value with \" and \\ resolved
      def self.unescape(body)
        body.gsub(/\\(["'\\])/) { Regexp.last_match(1) }
      end

      # Global scalar normalizer: every leaf becomes a string (or stays
      # nil). No stripping — name and type tokens are interior-bounded
      # in the grammar (class_run/type_run/quoted_name_run), so quoted
      # string values keep their padding verbatim (RS 3001 §String
      # values).
      rule(simple(:value)) { value.nil? ? value : value.to_s }

      # Block captures (definition bodies, block comments) read their
      # surrounding layout as content — a block's first line break and
      # closing indentation are layout, not prose. parsanol only fires
      # hash-keyed rules at selected tree positions, so the strip is a
      # post-pass walk, not a rule.
      BLOCK_KEYS = %i[definition comments].freeze

      # Captures that name a referenced declaration rather than the node
      # itself. Their positions are retained beside the node so tooling
      # can resolve references and rewrite them precisely.
      REFERENCE_KEYS = %i[
        type isa parent_class parent instance_type return_type parameter_type
        target namespace_ref wire field to association
      ].freeze
      REFERENCE_KEY_SET = REFERENCE_KEYS.to_h { |key| [key, true] }.freeze
      BLOCK_KEY_SET = BLOCK_KEYS.to_h { |key| [key, true] }.freeze

      def apply(tree, context = nil)
        processed = super
        attach_positions(tree, processed)
        processed
      end

      # Retains the source position of name/key captures as a :position
      # hash beside the transformed value, and strips block layout from
      # the definition/comments captures. One walk serves both: the
      # separate strip pass copied every node of the processed tree.
      # The document builder moves :position onto the model as
      # non-serialized metadata (see Positioned).
      def attach_positions(raw, processed)
        case raw
        when Hash
          return unless processed.is_a?(Hash)

          slice = capture_slice(raw[:name]) || capture_slice(raw[:key]) ||
            capture_slice(raw[:value_name]) || capture_slice(raw[:lml_version]) ||
            capture_slice(raw[:target])
          processed[:position] = position_hash(slice) if slice

          positions = nil
          raw.each do |key, raw_value|
            next unless processed.key?(key)

            if REFERENCE_KEY_SET.key?(key)
              found = first_slice(raw_value)
              (positions ||= {})[key] = position_hash(found) if found
            end
            value = processed[key]
            if BLOCK_KEY_SET.key?(key) && value.is_a?(String)
              processed[key] = value.strip
            else
              attach_positions(raw_value, value)
            end
          end
          processed[:reference_positions] = positions if positions
        when Array
          return unless processed.is_a?(Array)

          length = processed.length
          raw.each_with_index do |item, index|
            break if index >= length

            attach_positions(item, processed[index])
          end
        end
      end

      # A name capture is either a bare token (a Slice) or a quoted
      # string (a hash holding the inner Slice).
      def capture_slice(node)
        return node if node.is_a?(Parsanol::Slice)
        return node[:string] if node.is_a?(Hash) && node[:string].is_a?(Parsanol::Slice)

        nil
      end

      def first_slice(node)
        case node
        when Parsanol::Slice then node
        when Hash
          return node[:string] if node[:string].is_a?(Parsanol::Slice)

          node.each_value do |value|
            found = first_slice(value)
            return found if found
          end
          nil
        when Array
          node.each do |item|
            found = first_slice(item)
            return found if found
          end
          nil
        end
      end

      def position_hash(slice)
        offset = slice.offset
        line, column = line_and_column(slice, offset)
        {
          line: line,
          column: column,
          offset: offset,
          length: slice.content.to_s.bytesize,
        }
      end

      # Line/column lookup for a String input. Parsanol's Slice
      # recomputes the line by scanning the whole prefix for every
      # position; a document with many positioned captures was
      # quadratic in its size. Index the newline offsets once per
      # input and binary-search each position instead.
      def line_and_column(slice, offset)
        input = slice.input
        return slice.line_and_column unless input.is_a?(String)

        starts = line_starts(input)
        line = starts.bsearch_index { |start| start > offset } || starts.size
        line_start = starts[line - 1]
        tail = input.byteslice(line_start, offset - line_start).to_s
        [line, tail.force_encoding(Encoding::UTF_8).length + 1]
      end

      def line_starts(input)
        return @line_starts if @line_starts_input.equal?(input)

        starts = [0]
        bytes = input.b
        position = 0
        while (index = bytes.index("\n".b, position))
          position = index + 1
          starts << position
        end
        @line_starts_input = input
        @line_starts = starts.freeze
      end

      def strip_block_layout(node)
        case node
        when Hash
          node.each do |key, value|
            node[key] = if BLOCK_KEY_SET.key?(key) && value.is_a?(String)
                          value.strip
                        else
                          strip_block_layout(value)
                        end
          end
          node
        when Array then node.map! { |item| strip_block_layout(item) }
        else node
        end
      end
    end
  end
end
