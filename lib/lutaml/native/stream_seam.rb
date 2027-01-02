# frozen_string_literal: true

module Lutaml
  module Native
    # Ruby seam over the bundled extension's streaming lane
    # (lutaml/lutaml#2138).
    #
    # The extension exposes plan-handle entry points (`stream_read`,
    # `stream_write`, `stream_roundtrip`, `stream_capabilities`,
    # `stream_refusal_clauses`, `CancelToken`). This seam turns a model class
    # (a `Lutaml::Model::Collection` or a record model) plus a format into a
    # streaming plan for the record class and drives those entry points.
    #
    # The pure-Ruby JSONL/YAMLS/XML lanes remain the correctness reference.
    # When a stream is ineligible for the native lane (single-document format,
    # uncompiled lane, plan shape the builder refuses, or an option that only
    # the Ruby lane interprets) the seam falls back to the Ruby lane and
    # returns the engine's named refusal clause in the stats hash
    # (`:refusal_clause`) or `:fallback_reason`. Strict mode raises
    # `Lutaml::Native::FallbackError` instead.
    #
    # XML streaming follows the engine's record-element shape: the source is a
    # wrapper-rooted document whose direct children are the record elements
    # (`<records><record .../></records>`), and emission writes each record as
    # its own standalone XML document separated by a newline. Wrapper-framed
    # XML emission is refused by the engine with `stream.xml.wrapper-emit`; the
    # batch `Collection#to_xml` lane remains the wrapper document surface.
    module StreamSeam
      # Formats with a record boundary the streaming lane can execute.
      STREAM_FORMATS = %i[jsonl yamls xml].freeze

      # Single-document formats that refuse streaming with
      # `stream.full-tree-required` and fall back to the batch/Ruby lane.
      SINGLE_DOCUMENT_FORMATS = %i[json yaml toml hash].freeze

      # Options the extension's streaming entry points understand.
      STREAM_OPTION_KEYS = %i[
        max_record_bytes max_records max_total_bytes max_duration_ms
        cancel on_warning
      ].freeze

      # Internal flags Collection#from / #to_format add to the options hash.
      # They are not user options; strip them before native plan resolution.
      COLLECTION_INTERNAL_KEYS = %i[from_collection collection].freeze

      StreamPlan = ::Struct.new(:record_class, :plan, keyword_init: true)
      StreamFallback = ::Struct.new(:clause, :reason, keyword_init: true)

      # ---- Capability probes (safe without the extension) -----------------

      # Engine streaming capability rows, or [] when the extension is absent.
      def native_stream_capabilities
        ensure_extension_loaded!
        return [] unless extension_singleton_methods.include?(:stream_capabilities)

        stream_capabilities
      end

      # Engine streaming refusal clauses, or [] when the extension is absent.
      def native_stream_refusal_clauses
        ensure_extension_loaded!
        return [] unless extension_singleton_methods.include?(:stream_refusal_clauses)

        stream_refusal_clauses
      end

      # Process peak RSS in bytes from the extension's `getrusage` probe, or
      # nil when the extension or platform does not provide it.
      def native_peak_rss_bytes
        ensure_extension_loaded!
        return nil unless extension_singleton_methods.include?(:process_peak_rss_bytes)

        process_peak_rss_bytes
      end

      # Capability row for one format (`nil` when the engine is absent or
      # the format is unknown).
      def stream_capability_for(format)
        symbol = format.to_sym
        native_stream_capabilities.find { |entry| entry[:format] == symbol }
      end

      # Whether the engine reports the format's streaming lane compiled in.
      def stream_available?(format = :jsonl)
        capability = stream_capability_for(format)
        !capability.nil? && capability[:available] == true
      end

      # ---- High-level model streaming -------------------------------------

      # Stream records from `source` into the block, yielding each record in
      # order. `model_class` may be a `Lutaml::Model::Collection` (records are
      # its instance type) or a record model class.
      #
      # Returns a stats Hash with `:records`, `:skipped`, `:input_bytes`,
      # `:output_bytes`, `:peak_record_bytes`, `:elapsed_ms`, `:stopped`,
      # `:lane` (`:native` or `:ruby`), `:fallback`, `:refusal_clause` and
      # `:fallback_reason`.
      def stream_hydrate(model_class, format, source, options = {}, &block)
        raise ::ArgumentError, "stream_hydrate requires a block" unless block

        format = normalize_stream_format(format)
        options = normalize_stream_options(options)
        plan = stream_native_plan(model_class, format, options)
        if plan.is_a?(StreamPlan)
          native_options = native_read_options(plan.record_class, options)
          yielded = false
          begin
            stats = stream_read(plan.plan.handle, source, native_options) do |record|
              yielded = true
              yield(record)
            end
            return stream_result(stats, lane: :native, fallback: false)
          rescue StreamRefusalError => e
            raise if yielded

            plan = StreamFallback.new(clause: e.clause, reason: e.message)
          rescue UnsupportedPlanShapeError => e
            raise if yielded

            plan = StreamFallback.new(clause: nil, reason: e.message)
          end
        end
        stream_hydrate_fallback(model_class, format, source, options, plan, block)
      end

      # Convenience collector: returns `[records, stats]`.
      def stream_hydrate_all(model_class, format, source, options = {})
        records = []
        stats = stream_hydrate(model_class, format, source, options) do |record|
          records << record
        end
        [records, stats]
      end

      # Emit `records` (an Array or Enumerable of model instances, attribute
      # hashes or `ModelValue`s) one at a time into `sink` (a writable IO).
      def stream_emit(model_class, format, records, sink, options = {})
        format = normalize_stream_format(format)
        options = normalize_stream_options(options)
        plan = stream_native_plan(model_class, format, options)
        plan = polymorphic_emission_fallback(plan) if plan.is_a?(StreamPlan)
        if plan.is_a?(StreamPlan)
          call_options = native_write_options(options)
          begin
            stats = stream_write(plan.plan.handle, records, sink, call_options)
            return stream_result(stats, lane: :native, fallback: false)
          rescue StreamRefusalError => e
            plan = StreamFallback.new(clause: e.clause, reason: e.message)
          end
        end
        stream_emit_fallback(model_class, format, records, sink, options, plan)
      end

      # Emit records to a String (convenience over `stream_emit`).
      def stream_emit_string(model_class, format, records, options = {})
        require "stringio"
        sink = ::StringIO.new
        stream_emit(model_class, format, records, sink, options)
        output = sink.string
        if output.encoding == ::Encoding::ASCII_8BIT
          utf8 = output.dup.force_encoding(::Encoding::UTF_8)
          output = utf8 if utf8.valid_encoding?
        end
        output
      end

      # Pipe a stream source through the plan into a writable sink without
      # materializing records in Ruby.
      def stream_pipe(model_class, format, source, sink, options = {})
        format = normalize_stream_format(format)
        options = normalize_stream_options(options)
        plan = stream_native_plan(model_class, format, options)
        plan = polymorphic_emission_fallback(plan) if plan.is_a?(StreamPlan)
        if plan.is_a?(StreamPlan)
          call_options = native_write_options(options)
          begin
            stats = stream_roundtrip(plan.plan.handle, source, sink, call_options)
            return stream_result(stats, lane: :native, fallback: false)
          rescue StreamRefusalError => e
            plan = StreamFallback.new(clause: e.clause, reason: e.message)
          end
        end
        stream_pipe_fallback(model_class, format, source, sink, options, plan)
      end

      # ---- Model-path integration (Collection from/to) ---------------------

      # Native hydration fast path for `Collection.from_jsonl` /
      # `from_yamls`. Returns the Collection instance, or NOT_HANDLED so the
      # caller runs the Ruby lane. Streams with skipped records or a fallback
      # plan run the Ruby lane so diagnostics and edge semantics stay exact.
      def stream_hydrate_collection(model_class, format, data, options = {})
        return NOT_HANDLED unless native_collection_stream_eligible?(format, options)
        return NOT_HANDLED unless data.is_a?(::String)

        format = format.to_sym
        options = normalize_stream_options(options)
        native_options = options.except(*COLLECTION_INTERNAL_KEYS)
        plan = stream_native_plan(model_class, format, native_options)
        if polymorphic_stream_plan?(plan)
          fallback = StreamFallback.new(
            clause: nil,
            reason: "polymorphic model rows require the Ruby streaming emission lane",
          )
          raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?
          return NOT_HANDLED
        end
        unless plan.is_a?(StreamPlan)
          raise_stream_fallback!(model_class, format, plan) if stream_strict_fallback?
          return NOT_HANDLED
        end

        records = []
        call_options = native_read_options(plan.record_class, native_options)
        call_options[:on_warning] = noop_stream_warning
        begin
          stats = stream_read(plan.plan.handle, data, call_options) do |record|
            records << record
          end
        rescue StreamBoundsError, StreamCancelledError
          raise
        rescue StreamRefusalError, UnsupportedPlanShapeError, StreamError => e
          return stream_collection_fallback!(model_class, format, e)
        end
        if stats[:skipped].to_i.positive?
          fallback = StreamFallback.new(
            clause: nil,
            reason: "stream contains skipped records; the Ruby lane owns diagnostics",
          )
          raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?
          return NOT_HANDLED
        end

        collection_from(model_class, records, native_options[:register])
      end

      # Native emission fast path for `Collection#to_jsonl` / `to_yamls`.
      # Returns the serialized String, or NOT_HANDLED for the Ruby lane.
      def stream_emit_collection(instance, format, options = {})
        return NOT_HANDLED unless native_collection_stream_eligible?(format, options)

        model_class = instance.class
        format = format.to_sym
        options = normalize_stream_options(options)
        native_options = options.except(*COLLECTION_INTERNAL_KEYS)
        plan = stream_native_plan(model_class, format, native_options)
        if polymorphic_stream_plan?(plan)
          fallback = StreamFallback.new(
            clause: nil,
            reason: "polymorphic model rows require the Ruby streaming emission lane",
          )
          raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?
          return NOT_HANDLED
        end
        unless plan.is_a?(StreamPlan)
          raise_stream_fallback!(model_class, format, plan) if stream_strict_fallback?
          return NOT_HANDLED
        end

        require "stringio"
        sink = ::StringIO.new
        begin
          stream_write(
            plan.plan.handle, instance.collection, sink,
            native_write_options(native_options)
          )
        rescue StreamBoundsError, StreamCancelledError
          raise
        rescue StreamRefusalError, UnsupportedPlanShapeError, StreamError => e
          return stream_collection_emit_fallback!(instance, format, e)
        end
        output = sink.string
        if output.encoding == ::Encoding::ASCII_8BIT
          utf8 = output.dup.force_encoding(::Encoding::UTF_8)
          output = utf8 if utf8.valid_encoding?
        end
        output
      end

      private

      # ---- Option and format normalization ---------------------------------

      def normalize_stream_format(format)
        symbol = format.to_sym
        unless (STREAM_FORMATS + SINGLE_DOCUMENT_FORMATS).include?(symbol)
          raise ::ArgumentError, "unsupported stream format #{format.inspect}"
        end

        symbol
      end

      def normalize_stream_options(options)
        return {} if options.nil?
        unless options.is_a?(::Hash)
          raise ::ArgumentError, "stream options must be a Hash"
        end

        options.each_with_object({}) do |(key, value), out|
          name = key.is_a?(::String) || key.is_a?(::Symbol) ? key.to_sym : key
          out[name] = value
        end
      end

      def ruby_lane_options(options)
        options.except(*STREAM_OPTION_KEYS)
      end

      def native_read_options(record_class, options)
        call = {}
        STREAM_OPTION_KEYS.each do |key|
          call[key] = options[key] if options.key?(key)
        end
        call[:model] = record_class unless record_class.nil?
        register = options[:register]
        call[:register] = register_string(register) unless register.nil?
        call[:on_warning] = default_stream_warning unless call.key?(:on_warning)
        call
      end

      def native_write_options(options)
        call = {}
        STREAM_OPTION_KEYS.each do |key|
          call[key] = options[key] if options.key?(key)
        end
        call
      end

      def default_stream_warning
        lambda do |message|
          if defined?(::Lutaml::Model::Diagnostics)
            ::Lutaml::Model::Diagnostics.warn(
              code: "LUTAML_PARSE_WARNING", message: message,
            )
          else
            ::Kernel.warn(message)
          end
        end
      end

      def noop_stream_warning
        ->(_message) {}
      end

      # ---- Plan resolution -------------------------------------------------

      def stream_native_plan(model_class, format, options)
        if configured_lane == :ruby
          return StreamFallback.new(
            clause: nil,
            reason: "native lane disabled by configuration (native_kv_lane = :ruby)",
          )
        end
        unless native_lane_ractor_available?
          return StreamFallback.new(
            clause: nil,
            reason: "native streaming runs only in the main Ractor",
          )
        end
        unless plan_path_compatible?
          return StreamFallback.new(
            clause: nil,
            reason: "native extension is unavailable or below MIN_NATIVE_VERSION " \
                    "#{MIN_NATIVE_VERSION}",
          )
        end

        capability = stream_capability_for(format)
        if capability.nil?
          return StreamFallback.new(
            clause: nil,
            reason: "native extension does not advertise streaming capabilities",
          )
        end
        unless capability[:available] == true
          return StreamFallback.new(
            clause: capability[:refused_clause],
            reason: "native streaming lane for #{format} is unavailable",
          )
        end
        unless STREAM_FORMATS.include?(format)
          return StreamFallback.new(
            clause: capability[:refused_clause],
            reason: "native streaming supports jsonl, yamls and xml plans",
          )
        end

        extra_keys = options.keys - STREAM_OPTION_KEYS - %i[register]
        unless extra_keys.empty?
          return StreamFallback.new(
            clause: nil,
            reason: "options require the Ruby lane: " \
                    "#{extra_keys.map(&:inspect).join(', ')}",
          )
        end

        record_class = stream_record_class(model_class)
        if record_class.nil?
          return StreamFallback.new(
            clause: nil,
            reason: "model #{model_label(model_class)} is not a serializable model or collection",
          )
        end
        if collection_model?(model_class) &&
            !stream_collection_mapping_eligible?(model_class, format, options[:register])
          return StreamFallback.new(
            clause: nil,
            reason: "collection #{model_label(model_class)} mapping is not a " \
                    "single-record #{format} stream",
          )
        end

        plan = plan_for(record_class, format, options[:register])
        if plan.is_a?(PlanFailure)
          return StreamFallback.new(clause: nil, reason: plan.reason)
        end

        StreamPlan.new(record_class: record_class, plan: plan)
      end

      def stream_record_class(model_class)
        return nil unless model_class.is_a?(::Class)

        if collection_model?(model_class)
          model_class.instance_type
        elsif model_class.include?(::Lutaml::Model::Serialize)
          model_class
        end
      end

      # Whether any plan in the stream graph carries a polymorphic model
      # row. The engine's streaming emitter converts child scalars through
      # the declared child plan, which loses the concrete case plan's
      # typing; emission therefore stays on the Ruby lane while hydration
      # (which dispatches by discriminator correctly) keeps the native
      # lane.
      def polymorphic_stream_plan?(plan)
        return false unless plan.is_a?(StreamPlan)

        plans = plan.plan.result.graph[:plans]
        return false unless plans.is_a?(::Hash)

        plans.each_value.any? do |wire_plan|
          rows = wire_plan.is_a?(::Hash) ? wire_plan[:rows] : nil
          rows.is_a?(::Array) && rows.any? do |row|
            row.is_a?(::Hash) && row[:polymorphic_map]
          end
        end
      end

      def polymorphic_emission_fallback(plan)
        return plan unless polymorphic_stream_plan?(plan)

        StreamFallback.new(
          clause: nil,
          reason: "polymorphic model rows require the Ruby streaming emission lane",
        )
      end

      def collection_model?(klass)
        klass.is_a?(::Class) && klass < ::Lutaml::Model::Collection
      end

      def stream_collection_mapping_eligible?(klass, format, register)
        return false if klass.instance_name.nil? || klass.instance_type.nil?
        return false unless klass.mappings.key?(format)

        mapping = klass.mappings_for(format, register)
        return false if mapping.nil?

        if format == :xml
          rules = mapping.mappings(register)
          return false if rules.empty?

          return rules.all? { |rule| rule.to == klass.instance_name }
        end
        if format == :yamls &&
            mapping.is_a?(::Lutaml::Yamls::Adapter::Mapping) &&
            mapping.yamls_sequence
          return false
        end
        return false if mapping.instance_mapping?

        rules = mapping.mappings(register)
        return false if rules.empty?

        rules.all? do |rule|
          rule.to == klass.instance_name && rule.child_mappings.nil? &&
            !rule.root_mapping?
        end
      end

      def native_collection_stream_eligible?(format, options)
        format = format.to_sym
        return false unless STREAM_FORMATS.include?(format)
        return false if configured_lane == :ruby

        extra = ruby_lane_options(normalize_stream_options(options)).keys -
          %i[register] - COLLECTION_INTERNAL_KEYS
        extra.empty?
      rescue ::ArgumentError
        false
      end

      # ---- Fallback policy -------------------------------------------------

      def stream_strict_fallback?
        return false if configured_lane == :ruby
        return false unless configured_strict?
        # Mirror the KV seam: strict auto mode in a worker Ractor falls back
        # silently, strict native mode already raised in the Ractor probe.
        return false if configured_lane == :auto && !::Lutaml::Context.main?

        true
      end

      def raise_stream_fallback!(model_class, format, fallback)
        detail = if fallback.clause
                   "#{fallback.clause}: #{fallback.reason}"
                 else
                   fallback.reason.to_s
                 end
        raise FallbackError,
              "native stream fallback for #{model_label(model_class)} " \
              "(#{format}): #{detail}"
      end

      def stream_result(stats, lane:, fallback:, refusal_clause: nil,
fallback_reason: nil)
        base = {
          records: 0, skipped: 0, input_bytes: 0, output_bytes: 0,
          peak_record_bytes: 0, elapsed_ms: 0, stopped: false
        }
        base.merge(stats).merge(
          lane: lane,
          fallback: fallback,
          refusal_clause: refusal_clause,
          fallback_reason: fallback_reason,
        )
      end

      def monotonic_millis
        (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) * 1000).round
      end

      # ---- Ruby-lane fallbacks --------------------------------------------

      def stream_hydrate_fallback(model_class, format, source, options, fallback, block)
        raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?

        started = monotonic_millis
        ruby_options = ruby_lane_options(options)
        records, skipped, input_bytes = ruby_hydrate_records(
          model_class, format, source, ruby_options
        )
        records.each { |record| block.call(record) }
        stream_result(
          {
            records: records.length,
            skipped: skipped,
            input_bytes: input_bytes,
            elapsed_ms: monotonic_millis - started,
          },
          lane: :ruby,
          fallback: true,
          refusal_clause: fallback.clause,
          fallback_reason: fallback.reason,
        )
      end

      def stream_emit_fallback(model_class, format, records, sink, options, fallback)
        raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?

        started = monotonic_millis
        ruby_options = ruby_lane_options(options)
        list = materialize_stream_records(records)
        output = ruby_emit_output(model_class, format, list, ruby_options)
        sink.write(output)
        stream_result(
          {
            records: list.length,
            output_bytes: output.bytesize,
            elapsed_ms: monotonic_millis - started,
          },
          lane: :ruby,
          fallback: true,
          refusal_clause: fallback.clause,
          fallback_reason: fallback.reason,
        )
      end

      def stream_pipe_fallback(model_class, format, source, sink, options, fallback)
        raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?

        started = monotonic_millis
        ruby_options = ruby_lane_options(options)
        records, skipped, input_bytes = ruby_hydrate_records(
          model_class, format, source, ruby_options
        )
        output = ruby_emit_output(model_class, format, records, ruby_options)
        sink.write(output)
        stream_result(
          {
            records: records.length,
            skipped: skipped,
            input_bytes: input_bytes,
            output_bytes: output.bytesize,
            elapsed_ms: monotonic_millis - started,
          },
          lane: :ruby,
          fallback: true,
          refusal_clause: fallback.clause,
          fallback_reason: fallback.reason,
        )
      end

      def stream_collection_fallback!(model_class, format, error)
        fallback = StreamFallback.new(
          clause: error.is_a?(StreamRefusalError) ? error.clause : nil,
          reason: error.message,
        )
        raise_stream_fallback!(model_class, format, fallback) if stream_strict_fallback?

        NOT_HANDLED
      end

      def stream_collection_emit_fallback!(instance, format, error)
        fallback = StreamFallback.new(
          clause: error.is_a?(StreamRefusalError) ? error.clause : nil,
          reason: error.message,
        )
        raise_stream_fallback!(instance.class, format, fallback) if stream_strict_fallback?

        NOT_HANDLED
      end

      def ruby_hydrate_records(model_class, format, source, ruby_options)
        text = stream_source_text(source)
        input_bytes = text.bytesize
        if format == :xml
          return [
            ruby_xml_stream_records(model_class, text, ruby_options),
            0, input_bytes
          ]
        end
        if STREAM_FORMATS.include?(format)
          if collection_model?(model_class)
            collection = model_class.public_send(
              :"from_#{format}", text, ruby_options
            )
            [collection.to_a, 0, input_bytes]
          else
            records, skipped = stream_ruby_records(
              model_class, format, text, ruby_options
            )
            [records, skipped, input_bytes]
          end
        else
          parsed = model_class.public_send(
            :"from_#{format}", text, ruby_options
          )
          records = if parsed.is_a?(::Array)
                      parsed
                    elsif parsed.nil?
                      []
                    elsif collection_model?(model_class)
                      parsed.to_a
                    else
                      [parsed]
                    end
          [records, 0, input_bytes]
        end
      end

      def stream_source_text(source)
        return source if source.is_a?(::String)

        text = source.read
        text.nil? ? "" : text.to_s
      end

      # Ruby-lane XML stream hydration: parse the wrapper-rooted document
      # through the XML adapter and hydrate each direct record-element child
      # through the record model's normal `of(:xml, ...)` path. A Collection
      # model parses with its own XML mapping instead.
      def ruby_xml_stream_records(model_class, text, ruby_options)
        if collection_model?(model_class)
          collection = model_class.from_xml(text, ruby_options)
          return collection.to_a
        end

        mapping = model_class.mappings_for(:xml, ruby_options[:register])
        record_name = (mapping.root_element || mapping.element_name).to_s
        adapter = ::Lutaml::Model::Config.adapter_for(:xml)
        document = adapter.parse(text, ruby_options)
        document.root.element_children.select do |child|
          child.name.to_s == record_name
        end.map do |child|
          standalone = adapter.new(child, document.encoding)
          model_class.of(:xml, standalone, ruby_options)
        end
      end

      def stream_ruby_records(model_class, format, text, ruby_options)
        case format
        when :jsonl
          docs = ::Lutaml::Jsonl::Adapter::StandardAdapter.parse(text)
          records = docs.map do |doc|
            model_class.of(:jsonl, doc, ruby_options)
          end
          [records, 0]
        when :yamls
          docs = ::Lutaml::Model::Config.adapter_for(:yamls).parse(text, {})
          records = docs.compact.map do |doc|
            model_class.of(:yamls, doc, ruby_options)
          end
          [records, 0]
        else
          raise ::ArgumentError, "unsupported stream format #{format.inspect}"
        end
      end

      def ruby_emit_output(model_class, format, records, ruby_options)
        if format == :xml
          # Native record streams emit compact standalone documents; keep the
          # Ruby lane byte-identical unless the caller supplied XML options.
          options = ruby_options.empty? ? { indent: 0 } : ruby_options
          return records.map do |record|
            invoke_stream_serializer(record, :to_xml, options).to_s
          end.join("\n")
        end
        if STREAM_FORMATS.include?(format)
          if collection_model?(model_class)
            collection_from(model_class, records, ruby_options[:register])
              .public_send(:"to_#{format}", ruby_options)
              .to_s
          elsif format == :jsonl
            records.map do |record|
              invoke_stream_serializer(record, :to_json, ruby_options)
            end.join("\n")
          else
            records.map do |record|
              invoke_stream_serializer(record, :to_yaml, ruby_options).strip
            end.join("\n")
          end
        elsif collection_model?(model_class)
          collection_from(model_class, records, ruby_options[:register])
            .public_send(:"to_#{format}", ruby_options)
            .to_s
        elsif records.empty?
          ""
        elsif records.length == 1
          invoke_stream_serializer(
            records.first, :"to_#{format}", ruby_options
          ).to_s
        else
          raise ::ArgumentError,
                "streaming a single-document #{format} format expects one " \
                "record; got #{records.length}"
        end
      end

      def invoke_stream_serializer(record, method_name, ruby_options)
        if ruby_options.empty?
          record.public_send(method_name)
        else
          record.public_send(method_name, ruby_options)
        end
      end

      def collection_from(model_class, records, register)
        if register.nil?
          model_class.new(records)
        else
          model_class.new(records, lutaml_register: register)
        end
      end

      def materialize_stream_records(records)
        return records if records.is_a?(::Array)
        unless records.is_a?(::Enumerable)
          raise ::ArgumentError, "stream records must be an Array or Enumerable"
        end

        records.to_a
      end
    end
  end
end
