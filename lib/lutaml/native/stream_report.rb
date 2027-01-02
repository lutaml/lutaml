# frozen_string_literal: true

require "digest"
require "json"
require "stringio"
require "tempfile"

module Lutaml
  module Native
    # Streaming parity and bounded-memory report (lutaml/lutaml#2138,
    # lutaml/lutaml#2166).
    #
    # Generates a deterministic fixture on the fly, pipes it through the
    # native streaming lane from file to file, measures process RSS growth
    # while the stream runs, checks byte parity against the Ruby/batch lane,
    # and returns a machine-readable report. The `lutaml stream-report`
    # command and `bench/bench_native_stream.rb` print the same report.
    #
    # JSONL and XML record streams are supported, plus a plan-free XML event
    # profile (`xml_file:`) that streams an existing document through the
    # engine's incremental event reader and reports event counters, peak
    # event bytes, RSS and the configured ceilings.
    module StreamReport
      class Record < Lutaml::Model::Serializable
        attribute :id, :string
        attribute :code, :string
        attribute :title, :string

        json do
          map "id", to: :id
          map "code", to: :code
          map "title", to: :title
        end

        xml do
          element "record"
          map_attribute "id", to: :id
          map_element "code", to: :code
          map_element "title", to: :title
        end
      end

      class Directory < Lutaml::Model::Collection
        instances :records, Record

        jsonl { map_instances to: :records }
      end

      class XmlDirectory < Lutaml::Model::Collection
        instances :records, Record

        xml do
          element "records"
          map_element "record", to: :records
        end
      end

      DEFAULT_RSS_CAP_BYTES = 64 * 1024 * 1024

      module_function

      # Run the streaming report. Returns a Hash with the capability probes,
      # parity result, native stats, RSS measurements and pass/fail verdict.
      #
      # `format: :jsonl` (default) or `:xml` runs a generated record corpus
      # through `Lutaml::Native.stream_pipe`. Passing `xml_file:` instead
      # profiles that document through the plan-free XML event stream.
      def run(format: :jsonl, records: 2000, record_bytes: 256,
              memory_cap_bytes: 4 * 1024 * 1024, max_record_bytes: nil,
              xml_file: nil, rss_cap_bytes: DEFAULT_RSS_CAP_BYTES)
        if xml_file
          return run_xml_file(
            xml_file, memory_cap_bytes: memory_cap_bytes,
                      max_record_bytes: max_record_bytes,
                      rss_cap_bytes: rss_cap_bytes
          )
        end

        format = format.to_sym
        case format
        when :jsonl
          run_jsonl(
            records: records, record_bytes: record_bytes,
            memory_cap_bytes: memory_cap_bytes,
            max_record_bytes: max_record_bytes
          )
        when :xml
          run_xml(
            records: records, record_bytes: record_bytes,
            memory_cap_bytes: memory_cap_bytes,
            max_record_bytes: max_record_bytes
          )
        else
          raise ::ArgumentError,
                "unsupported stream report format #{format.inspect}"
        end
      end

      def run_jsonl(records:, record_bytes:, memory_cap_bytes:,
                    max_record_bytes: nil)
        max_record_bytes ||= record_bytes + 64
        warm_up
        Tempfile.create(["lutaml-stream-report", ".jsonl"]) do |source|
          Tempfile.create(["lutaml-stream-report-out", ".jsonl"]) do |target|
            source.binmode
            target.binmode
            write_fixture(source, records, record_bytes)
            source.flush
            input_bytes = source.size
            source.rewind

            native_peak, native_growth, stats = measure_peak_rss do
              source.rewind
              stream_native(
                source, target, records, input_bytes, max_record_bytes
              )
            end

            target.flush
            target.rewind
            output_bytes = target.size
            output_digest = Digest::SHA256.file(target.path).hexdigest

            expected_bytes, expected_digest, batch_peak, batch_growth =
              run_batch(source)
            parity = output_digest == expected_digest &&
              output_bytes == expected_bytes

            rss_measured = !native_growth.nil?
            memory_cap_ok = if rss_measured
                              native_growth <= memory_cap_bytes
                            else
                              stats[:peak_record_bytes].to_i <= max_record_bytes
                            end
            passed = parity && memory_cap_ok &&
              stats[:lane] == :native && !stats[:fallback]

            {
              format: :jsonl,
              records: records,
              record_bytes: record_bytes,
              max_record_bytes: max_record_bytes,
              input_bytes: input_bytes,
              output_bytes: output_bytes,
              expected_bytes: expected_bytes,
              parity: parity,
              sha256: output_digest,
              stats: stats,
              lane: stats[:lane],
              fallback: stats[:fallback],
              rss_measured: rss_measured,
              memory_cap_bytes: memory_cap_bytes,
              peak_rss_bytes: native_peak,
              rss_growth_bytes: native_growth,
              batch_peak_rss_bytes: batch_peak,
              batch_rss_growth_bytes: batch_growth,
              memory_cap_ok: memory_cap_ok,
              capabilities: Lutaml::Native.native_stream_capabilities,
              refusal_clauses: Lutaml::Native.native_stream_refusal_clauses,
              passed: passed,
            }
          end
        end
      end

      # XML record-stream report. Parity is per record: the streaming writer's
      # bytes equal the batch XML lane's compact emission of each record
      # hydrated from the wrapper document, joined by newlines.
      def run_xml(records:, record_bytes:, memory_cap_bytes:,
                  max_record_bytes: nil)
        max_record_bytes ||= (record_bytes * 2) + 256
        warm_up_xml
        Tempfile.create(["lutaml-stream-report", ".xml"]) do |source|
          Tempfile.create(["lutaml-stream-report-out", ".xml"]) do |target|
            source.binmode
            target.binmode
            write_xml_fixture(source, records, record_bytes)
            source.flush
            input_bytes = source.size
            source.rewind

            native_peak, native_growth, stats = measure_peak_rss do
              source.rewind
              stream_native_xml(
                source, target, records, input_bytes, max_record_bytes
              )
            end

            target.flush
            target.rewind
            output_bytes = target.size
            output_digest = Digest::SHA256.file(target.path).hexdigest

            expected_bytes, expected_digest, batch_peak, batch_growth =
              run_xml_batch(source)
            parity = output_digest == expected_digest &&
              output_bytes == expected_bytes

            rss_measured = !native_growth.nil?
            memory_cap_ok = if rss_measured
                              native_growth <= memory_cap_bytes
                            else
                              stats[:peak_record_bytes].to_i <= max_record_bytes
                            end
            passed = parity && memory_cap_ok &&
              stats[:lane] == :native && !stats[:fallback]

            {
              format: :xml,
              records: records,
              record_bytes: record_bytes,
              max_record_bytes: max_record_bytes,
              input_bytes: input_bytes,
              output_bytes: output_bytes,
              expected_bytes: expected_bytes,
              parity: parity,
              sha256: output_digest,
              stats: stats,
              lane: stats[:lane],
              fallback: stats[:fallback],
              rss_measured: rss_measured,
              memory_cap_bytes: memory_cap_bytes,
              peak_rss_bytes: native_peak,
              rss_growth_bytes: native_growth,
              batch_peak_rss_bytes: batch_peak,
              batch_rss_growth_bytes: batch_growth,
              memory_cap_ok: memory_cap_ok,
              capabilities: Lutaml::Native.native_stream_capabilities,
              refusal_clauses: Lutaml::Native.native_stream_refusal_clauses,
              passed: passed,
            }
          end
        end
      end

      # Profile one XML document through the plan-free incremental event
      # stream: event counters, maximum depth, peak event payload bytes, RSS
      # and configured ceilings.
      def run_xml_file(path, memory_cap_bytes: 4 * 1024 * 1024,
                       max_record_bytes: nil,
                       rss_cap_bytes: DEFAULT_RSS_CAP_BYTES)
        capability = Lutaml::Native.stream_capability_for(:xml)
        unless capability && capability[:available]
          raise ::NotImplementedError,
                "native XML streaming lane is unavailable " \
                "(#{capability && capability[:refused_clause]})"
        end
        warm_up_events
        options = {}
        options[:max_record_bytes] = max_record_bytes if max_record_bytes
        before = peak_rss_bytes
        stats = File.open(path, "rb") do |source|
          Lutaml::Native.stream_events(source, options) { |_event| nil }
        end
        after = peak_rss_bytes
        growth = if before.nil? || after.nil?
                   nil
                 else
                   [after - before, 0].max
                 end
        rss_cap_ok = after.nil? || after <= rss_cap_bytes
        memory_cap_ok = if max_record_bytes
                          stats[:peak_event_bytes].to_i <= max_record_bytes
                        elsif growth
                          growth <= memory_cap_bytes
                        else
                          true
                        end
        {
          schema: "lutaml-stream-report-v1",
          mode: "xml-file-events",
          xml_file: path,
          event_stats: stats,
          rss_measured: !growth.nil?,
          memory_cap_bytes: memory_cap_bytes,
          memory_cap_ok: memory_cap_ok,
          rss_cap_bytes: rss_cap_bytes,
          peak_rss_bytes: after,
          rss_growth_bytes: growth,
          rss_cap_ok: rss_cap_ok,
          capabilities: Lutaml::Native.native_stream_capabilities,
          refusal_clauses: Lutaml::Native.native_stream_refusal_clauses,
          passed: rss_cap_ok && memory_cap_ok && !stats[:stopped],
        }
      end

      # Render a report Hash as a plain-text table.
      def format_table(report)
        if report[:mode] == "xml-file-events"
          return format_xml_file_table(report)
        end

        lines = []
        lines << "Lutaml native streaming report"
        lines << "format: #{report[:format]}  records: #{report[:records]}  " \
                 "record_bytes: #{report[:record_bytes]}"
        lines << "lane: #{report[:lane]}  fallback: #{report[:fallback]}  " \
                 "parity: #{report[:parity]}"
        lines << "bytes: #{report[:input_bytes]} -> #{report[:output_bytes]}  " \
                 "sha256: #{report[:sha256]}"
        lines << "native peak_record_bytes: " \
                 "#{report.dig(:stats, :peak_record_bytes)}"
        lines << "rss growth: #{format_bytes(report[:rss_growth_bytes])} " \
                 "(cap #{format_bytes(report[:memory_cap_bytes])})  " \
                 "batch: #{format_bytes(report[:batch_rss_growth_bytes])}"
        lines << "memory_cap_ok: #{report[:memory_cap_ok]}  " \
                 "passed: #{report[:passed]}"
        capabilities = report[:capabilities].map do |entry|
          "#{entry[:format]}=#{entry[:available]}"
        end
        lines << "capabilities: #{capabilities.join(' ')}"
        lines << "refusal_clauses: " \
                 "#{report[:refusal_clauses].map { |c| c[:id] }.join(', ')}"
        lines.join("\n")
      end

      def format_xml_file_table(report)
        stats = report[:event_stats] || {}
        lines = []
        lines << "Lutaml native streaming report"
        lines << "mode: xml-file-events  xml_file: #{report[:xml_file]}"
        lines << "events: #{stats[:events]}  start_elements: " \
                 "#{stats[:start_elements]}  end_elements: " \
                 "#{stats[:end_elements]}  text: #{stats[:text_events]}  " \
                 "cdata: #{stats[:cdata_events]}  comments: " \
                 "#{stats[:comment_events]}  pi: " \
                 "#{stats[:processing_instruction_events]}"
        lines << "input_bytes: #{stats[:input_bytes]}  chunks: " \
                 "#{stats[:chunks]}  max_depth: #{stats[:max_depth]}  " \
                 "peak_event_bytes: #{stats[:peak_event_bytes]}"
        lines << "rss: #{format_bytes(report[:peak_rss_bytes])}  growth: " \
                 "#{format_bytes(report[:rss_growth_bytes])} (cap " \
                 "#{format_bytes(report[:rss_cap_bytes])})  " \
                 "rss_cap_ok: #{report[:rss_cap_ok]}  memory_cap_ok: " \
                 "#{report[:memory_cap_ok]}"
        lines << "passed: #{report[:passed]}"
        lines.join("\n")
      end

      # Load the Ruby seam, plan builder and plan cache before the measured
      # runs so lazy-file loading is not counted as streaming memory.
      def warm_up
        line = fixture_line(0, 32)
        Lutaml::Native.stream_pipe(
          Directory, :jsonl, ::StringIO.new(line), ::StringIO.new,
          max_record_bytes: 128, max_records: 1
        )
        lane = Lutaml::Model::Config.native_kv_lane
        Lutaml::Model::Config.native_kv_lane = :ruby
        Directory.from_jsonl(line).to_jsonl
      ensure
        Lutaml::Model::Config.native_kv_lane = lane
      end

      def warm_up_xml
        lane = Lutaml::Model::Config.native_kv_lane
        line = xml_fixture_record(0, 32)
        wrapper = "<records>#{line}</records>"
        Lutaml::Native.stream_pipe(
          XmlDirectory, :xml, ::StringIO.new(wrapper), ::StringIO.new,
          max_record_bytes: 512, max_records: 1
        )
        Lutaml::Model::Config.native_kv_lane = :ruby
        XmlDirectory.from_xml(wrapper).map { |record| record.to_xml(indent: 0) }
      ensure
        Lutaml::Model::Config.native_kv_lane = lane
      end

      def warm_up_events
        Lutaml::Native.stream_events("<r><a>1</a></r>") { |_event| nil }
      end

      def write_fixture(source, records, record_bytes)
        records.times do |index|
          source.write(fixture_line(index, record_bytes))
          source.write("\n") unless index == records - 1
        end
      end

      def write_xml_fixture(source, records, record_bytes)
        source.write("<records>")
        records.times do |index|
          source.write(xml_fixture_record(index, record_bytes))
        end
        source.write("</records>")
      end

      def fixture_line(index, record_bytes)
        id = format("R%06d", index)
        code = format("STD-%06d", index)
        overhead = "{\"id\":\"#{id}\",\"code\":\"#{code}\",\"title\":\"\"}".bytesize
        title = "x" * [record_bytes - overhead, 1].max
        "{\"id\":\"#{id}\",\"code\":\"#{code}\",\"title\":\"#{title}\"}"
      end

      def xml_fixture_record(index, record_bytes)
        id = format("R%06d", index)
        code = format("STD-%06d", index)
        overhead = "<record id=\"#{id}\"><code>#{code}</code>" \
                   "<title></title></record>".bytesize
        title = "x" * [record_bytes - overhead, 1].max
        "<record id=\"#{id}\"><code>#{code}</code>" \
          "<title>#{title}</title></record>"
      end

      def stream_native(source, target, records, input_bytes, max_record_bytes)
        Lutaml::Native.stream_pipe(
          Directory, :jsonl, source, target,
          max_record_bytes: max_record_bytes,
          max_records: records,
          max_total_bytes: input_bytes
        )
      end

      def stream_native_xml(source, target, records, input_bytes,
                            max_record_bytes)
        Lutaml::Native.stream_pipe(
          XmlDirectory, :xml, source, target,
          max_record_bytes: max_record_bytes,
          max_records: records,
          max_total_bytes: input_bytes
        )
      end

      def run_batch(source)
        lane = Lutaml::Model::Config.native_kv_lane
        strict = Lutaml::Model::Config.native_strict
        Lutaml::Model::Config.native_kv_lane = :ruby
        source.rewind
        peak, growth, output = measure_peak_rss do
          text = source.read
          collection = Directory.from_jsonl(text)
          rendered = collection.to_jsonl
          [rendered.bytesize, Digest::SHA256.hexdigest(rendered)]
        end
        [output[0], output[1], peak, growth]
      ensure
        Lutaml::Model::Config.native_kv_lane = lane
        Lutaml::Model::Config.native_strict = strict
      end

      def run_xml_batch(source)
        lane = Lutaml::Model::Config.native_kv_lane
        strict = Lutaml::Model::Config.native_strict
        Lutaml::Model::Config.native_kv_lane = :ruby
        source.rewind
        peak, growth, output = measure_peak_rss do
          text = source.read
          collection = XmlDirectory.from_xml(text)
          rendered = collection.map { |record| record.to_xml(indent: 0) }
            .join("\n")
          [rendered.bytesize, Digest::SHA256.hexdigest(rendered)]
        end
        [output[0], output[1], peak, growth]
      ensure
        Lutaml::Model::Config.native_kv_lane = lane
        Lutaml::Model::Config.native_strict = strict
      end

      def measure_peak_rss
        before = peak_rss_bytes
        result = yield
        after = peak_rss_bytes
        return [nil, nil, result] if before.nil? || after.nil?

        [after, [after - before, 0].max, result]
      end

      # Process peak resident set size in bytes. The extension's `getrusage`
      # probe is used when available; `/proc/self/status` (Linux) is the
      # pure-Ruby fallback.
      def peak_rss_bytes
        Lutaml::Native.native_peak_rss_bytes || proc_peak_rss_bytes
      end

      def proc_peak_rss_bytes
        status = "/proc/self/status"
        return nil unless File.exist?(status)

        text = File.read(status)
        kb = text[/^VmHWM:\s+(\d+)\s+kB/, 1] ||
          text[/^VmRSS:\s+(\d+)\s+kB/, 1]
        kb ? kb.to_i * 1024 : nil
      rescue StandardError
        nil
      end

      def format_bytes(bytes)
        return "n/a" if bytes.nil?

        if bytes >= 1024 * 1024
          format("%.2f MiB", bytes / (1024.0 * 1024.0))
        elsif bytes >= 1024
          format("%.1f KiB", bytes / 1024.0)
        else
          "#{bytes} B"
        end
      end
    end
  end
end
