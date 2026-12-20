# frozen_string_literal: true

module Lutaml
  module Store
    # JSON encoding and decoding through yeptris's native engine when the
    # optional yeptris gem is available, falling back to the standard json
    # library otherwise. The interface mirrors the json gem's module
    # functions that the store uses (parse with symbolize_names,
    # generate/dump, pretty_generate), so call sites keep their shape; the
    # error classes share the json gem's names, and lexical scope resolves
    # them to this module from inside the store's namespaces.
    module JSON
      begin
        require "yeptris"
        require "yeptris/json"
        YEPTRIS_AVAILABLE = true
      rescue LoadError
        require "json"
        YEPTRIS_AVAILABLE = false
      end

      class ParserError < Error; end
      class GeneratorError < Error; end

      class << self
        def parse(source, opts = nil)
          raise ParserError, "cannot parse #{source.class}" unless source.is_a?(String)

          value = load_json(source)
          opts&.fetch(:symbolize_names, false) ? deep_symbolize(value) : value
        end

        def generate(object)
          dump_json(object)
        rescue StandardError => e
          raise GeneratorError, e.message
        end
        alias dump generate

        def pretty_generate(object)
          return ::JSON.pretty_generate(object, strict: true) unless YEPTRIS_AVAILABLE

          pretty_value(object, 0)
        rescue StandardError => e
          raise GeneratorError, e.message
        end

        private

        def load_json(source)
          if YEPTRIS_AVAILABLE
            Yeptris::JSON.load(source)
          else
            ::JSON.parse(source)
          end
        rescue StandardError => e
          raise ParserError, e.message
        end

        def dump_json(object)
          if YEPTRIS_AVAILABLE
            Yeptris::JSON.dump(object)
          else
            ::JSON.generate(object, strict: true)
          end
        end

        def deep_symbolize(value)
          case value
          when Hash then value.to_h { |k, v| [k.to_sym, deep_symbolize(v)] }
          when Array then value.map { |v| deep_symbolize(v) }
          else value
          end
        end

        def pretty_value(value, depth)
          case value
          when Hash then pretty_object(value, depth)
          when Array then pretty_array(value, depth)
          else generate(value)
          end
        end

        def pretty_object(hash, depth)
          return "{}" if hash.empty?

          inner = hash.map do |key, value|
            "#{indent(depth + 1)}#{generate(key.to_s)}: #{pretty_value(value, depth + 1)}"
          end

          "{\n#{inner.join(",\n")}\n#{indent(depth)}}"
        end

        def pretty_array(array, depth)
          return "[]" if array.empty?

          inner = array.map do |value|
            "#{indent(depth + 1)}#{pretty_value(value, depth + 1)}"
          end

          "[\n#{inner.join(",\n")}\n#{indent(depth)}]"
        end

        def indent(depth)
          "  " * depth
        end
      end
    end
  end
end
