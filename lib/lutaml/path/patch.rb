# frozen_string_literal: true

require "date"
require "json"
require "time"

module Lutaml
  module Path
    # One patch operation: a put (replace/add) or delete at a compiled
    # path. The value is carried only for put operations.
    class PatchOperation
      attr_reader :action, :lens, :value

      def initialize(action, path, value = nil)
        @action = action.to_sym
        raise PatchError, "unknown patch operation #{action.inspect}" unless %i[put delete].include?(@action)

        @lens = path.is_a?(Lens) ? path : Lens.compile(path)
        @value = value
        freeze
      end

      def path
        lens.to_s
      end

      def put?
        action == :put
      end

      def delete?
        action == :delete
      end

      def apply(root)
        put? ? lens.put(root, value) : lens.delete(root)
      end

      def to_h
        result = { "op" => action.to_s, "path" => path }
        result["value"] = PatchCodec.encode_value(value) if put?
        result
      end

      def ==(other)
        other.instance_of?(self.class) &&
          action == other.action &&
          path == other.path &&
          value == other.value
      end
      alias eql? ==

      def hash
        [self.class, action, path, value].hash
      end

      def inspect
        return "#<Operation delete #{path}>" if delete?

        "#<Operation put #{path}=#{value.inspect}>"
      end
    end

    # Rebuilds lutaml-model Serializable values embedded in patch data.
    module PatchModelCodec
      module_function

      def encode_model(value)
        raise PatchError, "cannot serialize patch value of type #{value.class}" unless model_value?(value)

        class_name = value.class.name
        return PatchCodec.encode_value(value.to_hash) if class_name.nil? || class_name.empty?

        encode_named_model(class_name, value)
      end

      def encode_named_model(class_name, value)
        {
          PatchCodec::TYPE_KEY => "model",
          "class" => class_name,
          "value" => PatchCodec.encode_value(value.to_hash),
        }
      end

      def decode_model(hash)
        class_name = PatchDecode.field(hash, "class")
        klass = resolve_model_class(class_name)
        raw = decode_model_payload(class_name, hash)
        klass.from_hash(raw)
      rescue PatchError
        raise
      rescue StandardError => e
        raise PatchError, "cannot rebuild #{class_name}: #{e.message}"
      end

      def decode_model_payload(class_name, hash)
        raw = PatchDecode.decode_value(PatchDecode.field(hash, "value"))
        raise PatchError, "encoded model #{class_name} value must be a Hash" unless raw.is_a?(::Hash)

        raw
      end

      def resolve_model_class(name)
        validate_class_name!(name)
        constant = constant_scope(name)
        raise PatchError, "#{name} is not a lutaml-model Serializable class" unless model_class?(constant)

        constant
      rescue ::NameError
        raise PatchError, "unknown model class #{name.inspect}"
      end

      def validate_class_name!(name)
        return name if name.is_a?(::String) && !name.empty?

        raise PatchError, "encoded model is missing its class name"
      end

      def constant_scope(name)
        name.split("::", -1).reduce(::Object) do |scope, part|
          raise PatchError, "invalid model class name #{name.inspect}" if part.empty?

          scope.const_get(part, false)
        end
      end

      def model_class?(value)
        defined?(::Lutaml::Model::Serializable) &&
          value.is_a?(::Class) &&
          value <= ::Lutaml::Model::Serializable
      end

      def model_value?(value)
        defined?(::Lutaml::Model::Serializable) &&
          value.is_a?(::Lutaml::Model::Serializable)
      end
    end

    # Encodes patch payload values into stable JSON-compatible data. JSON
    # values pass through; symbols, dates/times, non-string-keyed hashes,
    # and Serializable models carry a type tag.
    module PatchCodec
      module_function

      TYPE_KEY = "__lutaml_path_type__"

      def encode_value(value)
        case value
        when nil, true, false, ::String, ::Numeric then value
        when ::Symbol then encode_symbol(value)
        when ::DateTime, ::Date, ::Time then encode_temporal(value)
        when ::Array then value.map { |item| encode_value(item) }
        when ::Hash then encode_hash(value)
        else PatchModelCodec.encode_model(value)
        end
      end

      def encode_symbol(value)
        { TYPE_KEY => "symbol", "value" => value.to_s }
      end

      def encode_temporal(value)
        case value
        when ::DateTime then temporal_hash("datetime", value.iso8601)
        when ::Date then temporal_hash("date", value.iso8601)
        else temporal_hash("time", value.iso8601(9))
        end
      end

      def temporal_hash(tag, text)
        { TYPE_KEY => tag, "value" => text }
      end

      def encode_hash(hash)
        return encode_plain_hash(hash) if plain_json_hash?(hash)

        { TYPE_KEY => "hash", "entries" => encode_entries(hash) }
      end

      def encode_entries(hash)
        hash.map { |key, value| [encode_value(key), encode_value(value)] }
      end

      def encode_plain_hash(hash)
        hash.each_with_object({}) do |(key, value), out|
          out[key] = encode_value(value)
        end
      end

      def plain_json_hash?(hash)
        hash.keys.all?(::String) && !hash.key?(TYPE_KEY)
      end
    end

    # Decodes patch payload values from the tagged wire representation.
    module PatchDecode
      module_function

      TEMPORAL_CLASSES = {
        "date" => ::Date,
        "datetime" => ::DateTime,
        "time" => ::Time,
      }.freeze

      def decode_value(value)
        case value
        when ::Array then value.map { |item| decode_value(item) }
        when ::Hash then decode_hash(value)
        else value
        end
      end

      def decode_hash(hash)
        dispatch_decoded(hash, normalized_tag(hash))
      end

      def normalized_tag(hash)
        tag_value(hash)&.to_s
      end

      def dispatch_decoded(hash, tag)
        case tag
        when "model" then PatchModelCodec.decode_model(hash)
        when "symbol" then decode_symbol(hash)
        when "hash" then decode_hash_entries(field(hash, "entries"))
        when "date", "datetime", "time" then decode_temporal_tag(tag, hash)
        when nil then decode_plain_hash(hash)
        else raise PatchError, "unknown encoded value tag #{tag.inspect}"
        end
      end

      def decode_plain_hash(hash)
        hash.each_with_object({}) do |(key, value), out|
          out[key] = decode_value(value)
        end
      end

      def decode_symbol(hash)
        value = field(hash, "value")
        raise PatchError, "encoded symbol value must be a String" unless value.is_a?(::String)

        value.to_sym
      end

      def decode_temporal_tag(tag, hash)
        decode_temporal(TEMPORAL_CLASSES.fetch(tag), hash)
      end

      def decode_temporal(klass, hash)
        value = field(hash, "value")
        raise PatchError, "encoded #{klass} value must be a String" unless value.is_a?(::String)

        klass.iso8601(value)
      rescue ::ArgumentError => e
        raise PatchError, "invalid encoded #{klass} value: #{e.message}"
      end

      def decode_hash_entries(entries)
        raise PatchError, "encoded hash is missing its entries" unless entries.is_a?(::Array)

        entries.each_with_object({}) do |pair, out|
          key, value = decode_entry_pair(pair)
          out[key] = value
        end
      end

      def decode_entry_pair(pair)
        unless pair.is_a?(::Array) && pair.length == 2
          raise PatchError, "encoded hash entry must be a [key, value] pair"
        end

        [decode_value(pair[0]), decode_value(pair[1])]
      end

      def tag_value(hash)
        key = PatchCodec::TYPE_KEY
        return hash[key] if hash.key?(key)
        return hash[key.to_sym] if hash.key?(key.to_sym)

        nil
      end

      def field(hash, key)
        return hash[key] if hash.key?(key)

        hash[key.to_sym]
      end

      def field?(hash, key)
        hash.key?(key) || hash.key?(key.to_sym)
      end
    end

    # Compiles StructuralDiff entries into path-addressed patch operations.
    module PatchCompiler
      module_function

      def from_entries(entries)
        put_ops = []
        delete_ops = []
        entries.each do |entry|
          operation = entry_operation(entry)
          next unless operation

          (operation.put? ? put_ops : delete_ops) << operation
        end
        Patch.new(put_ops + order_deletes(delete_ops))
      end

      def entry_operation(entry)
        path, left, right = entry_parts(entry)
        return nil if left.nil? && right.nil?

        normalized = normalize_entry_path(path)
        if right.nil? && !left.nil?
          PatchOperation.new(:delete, normalized)
        else
          PatchOperation.new(:put, normalized, right)
        end
      end

      def entry_parts(entry)
        if entry.is_a?(::Hash)
          [entry_field(entry, "path"), entry_field(entry, "left"),
           entry_field(entry, "right")]
        else
          [entry.path, entry.left, entry.right]
        end
      end

      def entry_field(entry, key)
        return entry[key] if entry.key?(key)

        entry[key.to_sym]
      end

      def normalize_entry_path(path)
        return path if path.is_a?(Lens)
        return format_path(path) if path.is_a?(::Array)
        raise PatchError, "unsupported diff entry path #{path.inspect}" unless path.is_a?(::String)

        normalize_entry_string(path)
      end

      def normalize_entry_string(path)
        raise PatchError, "diff entry path is empty" if path.empty?
        return path unless path.match?(/\[\d+\]/)

        format_path(parse_diff_path(path))
      end

      def parse_diff_path(path)
        tokens = path.scan(/\[(\d+)\]|([^.\[\]]+)/).map do |index, name|
          index ? index.to_i : name
        end
        raise PatchError, "diff entry path is empty" if tokens.empty?

        tokens
      end

      # Formats an array of attribute names / integer indices as a
      # lutaml-path dotted path.
      def format_path(segments)
        raise PatchError, "diff entry path is empty" if segments.empty?

        segments.each_with_index.map do |segment, index|
          formatted_segment(segment, index)
        end.join
      end

      def formatted_segment(segment, index)
        return format_index(segment, index) if segment.is_a?(::Integer)

        name = escape_segment(segment.to_s)
        index.zero? ? name : ".#{name}"
      end

      def format_index(segment, index)
        raise PatchError, "diff entry index cannot be negative" if segment.negative?

        index.zero? ? segment.to_s : ".#{segment}"
      end

      def escape_segment(name)
        name.gsub(/::|\./) { |match| "\\#{match}" }
      end

      def order_deletes(operations)
        operations.sort_by do |operation|
          [-terminal_index(operation), operation.path]
        end
      end

      def terminal_index(operation)
        last = operation.lens.steps.last
        return -1 unless numeric_step?(last)

        last.name.to_i
      end

      def numeric_step?(step)
        step && !step.pattern? && step.name.match?(/\A\d+\z/)
      end
    end

    # Parses and renders the stable patch Hash/JSON wire format.
    module PatchFormat
      module_function

      def to_h(patch)
        {
          "version" => Patch::FORMAT_VERSION,
          "operations" => patch.operations.map(&:to_h),
        }
      end

      def from_h(hash)
        raise PatchError, "patch data must be a Hash" unless hash.is_a?(::Hash)

        validate_version!(field(hash, "version"))
        raw = field(hash, "operations")
        raise PatchError, "patch operations must be an Array" unless raw.is_a?(::Array)

        Patch.new(raw.map { |operation| parse_operation(operation) })
      end

      def validate_version!(version)
        return if version == Patch::FORMAT_VERSION

        raise PatchError, "unsupported patch version #{version.inspect}"
      end

      def parse_operation(raw)
        raise PatchError, "patch operation must be a Hash" unless raw.is_a?(::Hash)

        action = field(raw, "op").to_s
        path = validate_path!(field(raw, "path"))
        build_operation(action, path, raw)
      end

      def validate_path!(path)
        raise PatchError, "patch operation path must be a String" unless path.is_a?(::String) && !path.empty?

        path
      end

      def build_operation(action, path, raw)
        case action
        when "put" then build_put(path, raw)
        when "delete" then PatchOperation.new(:delete, path)
        else raise PatchError, "unknown patch operation #{action.inspect}"
        end
      end

      def build_put(path, raw)
        raise PatchError, "put operation is missing its value" unless field?(raw, "value")

        PatchOperation.new(:put, path,
                           PatchDecode.decode_value(field(raw, "value")))
      end

      def from_json(json)
        raise PatchError, "patch JSON must be a String" unless json.is_a?(::String)

        from_h(::JSON.parse(json))
      rescue ::JSON::ParserError => e
        raise PatchError, "invalid patch JSON: #{e.message}"
      end

      def to_json(patch, *args)
        to_h(patch).to_json(*args)
      end

      def field(hash, key)
        return hash[key] if hash.key?(key)

        hash[key.to_sym]
      end

      def field?(hash, key)
        hash.key?(key) || hash.key?(key.to_sym)
      end
    end

    # A patch is an ordered, immutable sequence of path-addressed put and
    # delete operations. Patches are produced by `Lutaml::Path.patch`
    # (or compiled from StructuralDiff entries with `Patch.from_entries`),
    # applied in place with `#apply`, composed with `#compose`, and
    # serialized to a stable Hash/JSON representation with `#to_h` /
    # `Patch.from_h` (or `#to_json` / `Patch.from_json`).
    #
    # Every operation addresses its target with a compiled Lens, so
    # applying a patch reuses the compiled path; no path is evaluated as
    # code. Values use JSON-compatible data types; lutaml-model
    # Serializable values are encoded as a tagged class name plus their
    # framework-provided `to_hash`, and rebuilt via `from_hash`.
    class Patch
      FORMAT_VERSION = 1
      Operation = PatchOperation

      include Enumerable

      attr_reader :operations

      def self.from_entries(entries)
        PatchCompiler.from_entries(entries)
      end

      def self.from_h(hash)
        PatchFormat.from_h(hash)
      end

      def self.from_json(json)
        PatchFormat.from_json(json)
      end

      def initialize(operations = [])
        @operations = Array(operations).freeze
        freeze
      end

      def each(&block)
        operations.each(&block)
      end

      def size
        operations.size
      end
      alias length size

      def empty?
        operations.empty?
      end

      # Applies every operation in order to `root`, mutating it in place
      # and returning it.
      def apply(root)
        operations.each { |operation| operation.apply(root) }
        root
      end

      # Returns a new Patch applying this patch's operations followed by
      # `other`'s operations.
      def compose(other)
        raise ArgumentError, "can only compose with another Patch" unless other.is_a?(self.class)

        self.class.new(operations + other.operations)
      end

      def +(other)
        compose(other)
      end

      def to_h
        PatchFormat.to_h(self)
      end

      def to_json(*args)
        PatchFormat.to_json(self, *args)
      end

      def ==(other)
        other.instance_of?(self.class) && to_h == other.to_h
      end
      alias eql? ==

      def hash
        to_h.hash
      end

      def inspect
        "#<#{self.class} operations=#{operations.size}>"
      end
    end
  end
end
