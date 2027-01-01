# frozen_string_literal: true

require "digest"
require "json"
require "stringio"
require "tempfile"

module Lutaml
  module Native
    # Streaming parity and bounded-memory report (lutaml/lutaml#2138).
    #
    # Generates a deterministic JSONL fixture on the fly, pipes it through the
    # native streaming lane from file to file, measures process RSS growth
    # while the stream runs, checks byte parity against the Ruby lane, and
    # returns a machine-readable report. The `lutaml stream-report` command and
    # `bench/bench_native_stream.rb` print the same report.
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
      end

      class Directory < Lutaml::Model::Collection
        instances :records, Record

        jsonl { map_instances to: :records }
      end

      module_function

      # Run the streaming report. Returns a Hash with the capability probes,
      # parity result, native stats, RSS measurements and pass/fail verdict.
      def run(records: 2000, record_bytes: 256,
              memory_cap_bytes: 4 * 1024 * 1024, max_record_bytes: nil)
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

      # Render a report Hash as a plain-text table.
      def format_table(report)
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

      def write_fixture(source, records, record_bytes)
        records.times do |index|
          source.write(fixture_line(index, record_bytes))
          source.write("\n") unless index == records - 1
        end
      end

      def fixture_line(index, record_bytes)
        id = format("R%06d", index)
        code = format("STD-%06d", index)
        overhead = "{\"id\":\"#{id}\",\"code\":\"#{code}\",\"title\":\"\"}".bytesize
        title = "x" * [record_bytes - overhead, 1].max
        "{\"id\":\"#{id}\",\"code\":\"#{code}\",\"title\":\"#{title}\"}"
      end

      def stream_native(source, target, records, input_bytes, max_record_bytes)
        Lutaml::Native.stream_pipe(
          Directory, :jsonl, source, target,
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
