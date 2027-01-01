# frozen_string_literal: true

require "json"
require "parsanol"
require "parsanol/parg"

module Lutaml
  module Lml
    # A lens whose get is defined by a PARG grammar (rung 6,
    # lutaml/lutaml#1437). The grammar's bindings turn the parse into
    # the attribute map; the :hash materialization turns the map into
    # the typed instance. Binding registers the grammar as a
    # lutaml format, so every model class gains from_<format>,
    # and the existing lenses (xml, yaml, json, ...) apply to the
    # result unchanged.
    #
    #   Lutaml::Lml::GrammarLens.bind(:ini, grammar: "ini.parg", entry: "main")
    #   IniFile.from_ini("[core]\nname = x\n")
    #
    # Leaves the grammar does not cast stay text; the grammar's
    # declared casts and the model's attribute types are the only
    # conversions.
    #
    # The reverse direction (put, lutaml/lutaml#1440): `put` hands the
    # lens emission templates keyed by the bound attribute
    # ({ sections: "[{name}]\n", settings: "{key} = {value}\n" }); the
    # writer renders the model's value map through them and GetPut
    # holds — serialize, parse again, the same model. A grammar block's
    # `put` lines (lutaml/lutaml#1439) compile to the same option.
    # Canonical formatting only: comment preservation is the complement
    # rung (v2).
    class GrammarLens
      RACTOR_LENS_SLOT = :__lutaml_grammar_lens_ractor_cache__
      @shared_descriptors = Lutaml::Context.publish({})

      class Error < ::Lutaml::Lml::Error; end

      # Raised by to_<format>: the lens has no writer yet.
      class WriterUnavailableError < Error; end

      # Raised by to_<format>: a non-empty value has no emission
      # template (writing it would silently drop it and break GetPut),
      # or a template references a field the bound captures do not
      # carry.
      class MissingTemplateError < Error; end

      class << self
        # The lenses bound so far, by format.
        def lenses
          @lenses ||= {}
        end

        # Return the bound lens for a format, rebuilding a per-Ractor copy
        # from the shareable bind descriptor in non-main Ractors.
        def lens_for(format)
          format = format.to_sym
          return lenses[format] if Lutaml::Context.main?

          cache = Lutaml::Context.local(RACTOR_LENS_SLOT, {})
          cache[format] ||= build_lens(shared_descriptors.fetch(format))
        end

        # grammar: an artifact, a path to one (the loader prefers the
        # packed .pargc sibling), or PARG source text. put: the writer's
        # emission templates, keyed by the bound attribute.
        def bind(format, grammar:, entry:, tables_dir: nil, mode: :native,
                 put: nil)
          format = format.to_sym
          if Lutaml::Model::FormatRegistry.registered?(format) && !lenses.key?(format)
            raise Error,
                  "format :#{format} is already registered; " \
                  "GrammarLens binds new formats and re-binds its own"
          end

          artifact, artifact_path = load_grammar_with_path(
            grammar, tables_dir: tables_dir
          )
          lens = new(
            format: format,
            artifact: artifact,
            artifact_path: artifact_path,
            entry: entry.to_s,
            mode: mode,
            put: put,
          )
          lens.register
          lenses[format] = lens
          lens_descriptors[format] = build_descriptor(
            lens, format, entry, mode, put
          )
          publish_shared_descriptors!
          lens
        end

        # grammar: an artifact, a path to a .parg source or a compiled
        # artifact (.json, or .pargc — the loader prefers the packed
        # sibling), or PARG source text.
        def load_grammar(grammar, tables_dir: nil)
          load_grammar_with_path(grammar, tables_dir: tables_dir).first
        end

        # The loaded artifact plus the path the native grammar-lens lane
        # can load it from (nil when the grammar was supplied as an
        # artifact object or inline PARG source text, which has no path).
        def load_grammar_with_path(grammar, tables_dir: nil)
          return [grammar, nil] if grammar.is_a?(Parsanol::PARG::Artifact)

          path = grammar.to_s
          if File.exist?(path)
            artifact = if path.end_with?(".parg")
                         compile_source(File.read(path, encoding: "UTF-8"))
                       else
                         Parsanol::PARG::Artifact.load(
                           path, tables_dir: tables_dir
                         )
                       end
            return [artifact, path]
          end
          raise Error, "grammar file not found: #{path}" if path.end_with?(".parg", ".pargc", ".json")

          [compile_source(path), nil]
        end

        def compile_source(source)
          document = Parsanol::PARG::Parser.new(source).parse
          Parsanol::PARG::Artifact.new(
            Parsanol::PARG::Compiler.compile(document).envelope, nil, nil
          )
        end

        # RFC 8785 (JCS) canonical JSON of a value tree. The engine's
        # canonicalizer (parsanol 1.8.4's Magnus doors, rs#924) is the
        # reference — exact UTF-16 key order and ECMAScript float
        # spelling — and the pure-Ruby sort is the fallback for an
        # extension without the doors (exact for text- and integer-
        # valued trees; floats follow Ruby there).
        def canonical_json(value)
          if engine_canonical?
            ::Parsanol::PARG.canonical_json(value)
          else
            JSON.generate(sort_keys(value))
          end
        end

        def canonical_sha256(value)
          if engine_canonical?
            ::Parsanol::PARG.canonical_sha256(value)
          else
            require "digest"
            Digest::SHA256.hexdigest(canonical_json(value))
          end
        end

        # Whether the loaded parsanol extension carries the canonical
        # doors. Memoized: the extension loads once.
        def engine_canonical?
          return @engine_canonical unless @engine_canonical.nil?

          @engine_canonical = !defined?(::Parsanol::PARG.canonical_available?).nil? &&
            ::Parsanol::PARG.canonical_available?
        rescue ::NameError
          @engine_canonical = false
        end

        private

        def shared_descriptors
          @shared_descriptors
        end

        def lens_descriptors
          @lens_descriptors ||= {}
        end

        def build_descriptor(lens, format, entry, mode, put)
          {
            format: format,
            entry: entry.to_s.dup.freeze,
            mode: mode,
            artifact_path: lens.artifact_path&.dup&.freeze,
            put: (put || {}).to_h { |key, template| [key.to_s.dup.freeze, template.to_s.dup.freeze] },
            envelope: Lutaml::Context.shareable_copy(lens.artifact.envelope),
          }
        end

        def publish_shared_descriptors!
          return unless Lutaml::Context.main?

          @shared_descriptors = Lutaml::Context.publish(lens_descriptors)
        end

        def build_lens(descriptor)
          artifact = Parsanol::PARG::Artifact.new(
            descriptor[:envelope], nil, nil
          )
          new(
            format: descriptor[:format],
            artifact: artifact,
            artifact_path: descriptor[:artifact_path],
            entry: descriptor[:entry],
            mode: descriptor[:mode],
            put: descriptor[:put],
          )
        end

        def sort_keys(value)
          case value
          when ::Hash
            value.keys.sort.to_h { |key| [key.to_s, sort_keys(value[key])] }
          when ::Array
            value.map { |item| sort_keys(item) }
          else
            value
          end
        end
      end

      attr_reader :format, :artifact, :artifact_path, :entry, :mode, :put

      def initialize(format:, artifact:, entry:, mode: :native, put: nil,
                     artifact_path: nil)
        @format = format
        @artifact = artifact
        @artifact_path = artifact_path
        @entry = entry
        @mode = mode
        @put = (put || {}).to_h { |key, template| [key.to_s, template] }
        @native_lane = [:native, "native"].include?(mode) &&
          !artifact_path.nil?
      end

      # The attribute map for +input+: the grammar's bindings applied
      # to its parse tree.
      #
      # When the lens was bound from an artifact file path, the caller
      # asked for the native engine, and the Parsanol native backend is
      # absent, the bundled extension's native grammar-lens lane
      # (lutaml/lutaml#2139) runs the parse-and-bind in one call; its
      # bound map is restored to the Parsanol lane's symbol-keyed shape.
      # A native refusal (including a parse failure, where the Parsanol
      # lane owns the Ruby exception class) falls back to the Parsanol
      # artifact lane.
      def values(input)
        native_error = nil
        if native_lane_eligible?
          begin
            bound = Lutaml::Native.native_lens_parse_and_bind(
              @artifact_path, entry, input
            )
            unless bound.equal?(Lutaml::Native::NOT_HANDLED)
              return symbolize_bound(bound)
            end
          rescue StandardError => e
            raise unless Lutaml::Native.native_lane_error?(e)

            native_error = e
          end
        end
        bound = artifact.parse_and_bind(entry, input, mode: mode)
        if native_error
          Lutaml::Native.warn_lml_fallback(
            :grammar_lens, "#{native_error.class}: #{native_error.message}"
          )
        end
        bound
      end

      # Whether to_<format> can write: the lens carries emission
      # templates.
      def writer_available?
        !put.empty?
      end

      # The reverse writer (lutaml/lutaml#1440): the model's value map
      # (the framework's own to_hash) rendered through the emission
      # templates, keyed by the bound attribute, in the map's order. A
      # non-empty value without a template raises — writing it silently
      # would break GetPut.
      #
      # With the native grammar-lens lane available the write runs in
      # the extension; a refusal falls back to the Ruby renderer so the
      # Ruby `MissingTemplateError` stays the raised class.
      def write(instance)
        values = instance.to_hash
        native_error = nil
        if native_lane_eligible?
          begin
            rendered = Lutaml::Native.native_lens_write(
              @artifact_path, entry, values, put
            )
            return rendered unless rendered.equal?(Lutaml::Native::NOT_HANDLED)
          rescue StandardError => e
            raise unless Lutaml::Native.native_lane_error?(e)

            native_error = e
          end
        end
        rendered = ruby_write(values)
        if native_error
          Lutaml::Native.warn_lml_fallback(
            :grammar_lens_write,
            "#{native_error.class}: #{native_error.message}",
          )
        end
        rendered
      end

      private

      # The native lane can serve a lens only when the grammar came from
      # an artifact file path and the caller asked for the native engine,
      # and only when the Parsanol native backend is absent: when it is
      # present the Parsanol batch lane is the faster native lane (about
      # 0.11 ms versus 0.15 ms per INI parse-and-bind); when it is absent
      # the Parsanol lane falls back to its pure-Ruby interpreter (about
      # 0.40 ms) and the bundled extension is selected. `mode: :ruby` and
      # `mode: :reference` stay on their Parsanol lanes. Lane availability
      # (main Ractor, config, compiled features) is the seam's gate.
      def native_lane_eligible?
        @native_lane && Lutaml::Context.main? &&
          Lutaml::Native.native_grammar_lens_selected?
      end

      # The Parsanol lane's bound map is symbol-keyed at every level
      # (scalar bindings, array-group prefixes and element fields); the
      # native JSON wire returns string keys, so they are restored here.
      def symbolize_bound(value)
        case value
        when ::Hash
          value.each_with_object({}) do |(key, item), out|
            out[key.is_a?(::String) ? key.to_sym : key] =
              symbolize_bound(item)
          end
        when ::Array
          value.map { |item| symbolize_bound(item) }
        else
          value
        end
      end

      def ruby_write(values)
        values.filter_map do |key, value|
          template = put[key.to_s]
          if template.nil?
            raise MissingTemplateError,
                  "the :#{format} lens has no put template for the " \
                  "attribute '#{key}'"
          end

          render_template(template, value)
        end.join
      end

      public

      def register
        format_name = format

        adapter = Class.new do
          fmt = format_name

          Lutaml::Context.define_shareable_singleton_method(
            self, :parse
          ) do |data, _options = {}|
            Lutaml::Lml::GrammarLens.lens_for(format_name).values(data)
          end

          # AdapterResolver derives the adapter type from the class
          # name: "...::IniAdapter" resolves to :ini.
          Lutaml::Context.define_shareable_singleton_method(
            self, :name
          ) do
            "Lutaml::Lml::GrammarLens::#{format_name.to_s.capitalize}Adapter"
          end

          # The document role the writer flow needs: the transformer's
          # model_to_data already produced the text; the adapter wraps
          # it and hands it back through to_<format>.
          Lutaml::Context.define_shareable_method(
            self, :initialize
          ) do |value, **|
            @value = value
          end

          Lutaml::Context.define_shareable_method(
            self, :"to_#{fmt}"
          ) do |*_options|
            @value
          end
        end

        transformer = Class.new do
          Lutaml::Context.define_shareable_singleton_method(
            self, :data_to_model
          ) do |model_class, data, _format, options = {}|
            Lutaml::Model::Config.transformer_for(:hash)
              .data_to_model(model_class, data, :hash, options)
          end

          Lutaml::Context.define_shareable_singleton_method(
            self, :model_to_data
          ) do |_model_class, instance, _lens_format, _options = {}|
            lens = Lutaml::Lml::GrammarLens.lens_for(format_name)
            unless lens.writer_available?
              raise WriterUnavailableError,
                    "the :#{lens.format} lens has no writer yet " \
                    "(declare put templates — lutaml/lutaml#1440)"
            end

            lens.write(instance)
          end
        end

        mapping_class = Class.new(Lutaml::KeyValue::Mapping) do
          Lutaml::Context.define_shareable_method(
            self, :initialize
          ) { super(format_name) }
          Lutaml::Context.define_shareable_method(
            self, :dup_instance
          ) { self.class.new }
        end

        Lutaml::Model::FormatRegistry.register(
          format_name,
          mapping_class: mapping_class,
          adapter_class: adapter,
          transformer: transformer,
          key_value: true,
          error_types: [Parsanol::ParseFailed, Parsanol::PARG::BindError],
          lml_export: false,
        )
        self
      end

      private

      # Arrays render per item (a collection binding); a hash renders
      # once (a nested map); a scalar renders as {value}. nil and empty
      # collections emit nothing.
      def render_template(template, value)
        case value
        when nil
          ""
        when ::Array
          value.map { |item| interpolate(template, fields_of(item)) }.join
        when ::Hash
          interpolate(template, value)
        else
          interpolate(template, { "value" => value })
        end
      end

      def fields_of(item)
        return item unless item.is_a?(::Lutaml::Model::Serialize)

        item.to_hash
      end

      # {field} interpolates the item's bound capture; a nil capture
      # renders empty, a field the captures do not carry raises. `false`
      # renders "false" — the Rust writer's contract (#906): `||` would
      # fall through a false capture to the symbol key and then render
      # empty, breaking GetPut for boolean fields.
      def interpolate(template, fields)
        template.gsub(/\{(\w+)\}/) do
          name = Regexp.last_match(1)
          unless fields.key?(name) || fields.key?(name.to_sym)
            raise MissingTemplateError,
                  "the :#{format} put template references the absent " \
                  "field '#{name}'"
          end

          found = fields.fetch(name) { fields[name.to_sym] }
          found.nil? ? "" : found.to_s
        end
      end
    end
  end
end
