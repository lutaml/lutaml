# frozen_string_literal: true

require "json"
require "stringio"
require "tempfile"
require "lutaml/model"

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

# Real fixtures for the streaming extension specs. No test doubles: every
# model, IO and plan below is a real object exercised through the public
# entry points.
# rubocop:disable-next Metrics/ModuleLength, Metrics/MethodLength
module StreamSpecFixtures
  module_function

  def record_plan(format: "jsonl", unmapped: true)
    {
      plan_version: 1,
      plans: {
        "record@default" => {
          plan_version: 1,
          format: format,
          model: "Record",
          register: "default",
          rows: [
            { kind: "scalar", wire: "id", attribute: "id",
              type: "string", absent_action: "set" },
            { kind: "scalar", wire: "code", attribute: "code",
              type: "string", absent_action: "set" },
            { kind: "scalar", wire: "title", attribute: "title",
              type: "string", absent_action: "set" },
          ],
          unmapped: if unmapped
                      { target: "extra", claimed: %w[id code title] }
                    end,
        },
      },
    }
  end

  class Record < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :code, :string
    attribute :title, :string
    attribute :extra, :hash

    json do
      map "id", to: :id
      map "code", to: :code
      map "title", to: :title
      map_unmapped to: :extra
    end
  end

  # A source whose read fails with a real Ruby exception.
  class FailingReader
    def initialize(message = "read failed")
      @message = message
    end

    def readpartial(_size)
      raise IOError, @message
    end
  end

  # A real source implementing only the one-argument readpartial contract.
  class OneArgReader
    def initialize(data)
      @io = StringIO.new(data)
    end

    def readpartial(size)
      @io.readpartial(size)
    end
  end

  # A source with neither `readpartial` nor `read`.
  class EmptySource
    # Intentionally exposes neither readpartial nor read.
    def closed?
      false
    end
  end

  # A sink whose write fails with a real Ruby exception.
  class FailingWriter
    def write(_data)
      raise IOError, "write failed"
    end
  end

  # A real writable sink that records the caller probe value at write time.
  class ObservingSink
    attr_reader :bytes, :observed_counter

    def initialize(probe)
      @probe = probe
      @bytes = +"".b
    end

    def write(data)
      @observed_counter = @probe.call
      @bytes << data
      data.bytesize
    end
  end

  def jsonl_lines
    [
      { id: "1", code: "A", title: "one" },
      { id: "2", code: "B", title: "two" },
    ]
  end

  def jsonl_input
    jsonl_lines.map { |line| JSON.generate(line) }.join("\n")
  end
end

RSpec.describe Lutaml::Native, "streaming" do
  before { described_class.clear_plans }
  after { described_class.clear_plans }

  def register_record(format: :jsonl, generation: 1, unmapped: true)
    described_class.register_plan(
      "Record", format, "default", generation,
      StreamSpecFixtures.record_plan(format: format.to_s, unmapped: unmapped)
    )
  end

  describe "capability probes" do
    it "advertises the streaming atoms on capabilities" do
      capabilities = described_class.capabilities
      expect(capabilities).to include(:stream, :stream_jsonl, :stream_yamls)
      expect(capabilities).not_to include(:stream_xml)
    end

    it "reports per-format streaming capabilities in a stable shape" do
      rows = described_class.stream_capabilities
      expect(rows).to all(include(:format, :lane, :available, :shape,
                                  :refused_clause))
      by_format = rows.to_h { |row| [row[:format], row] }

      expect(by_format[:jsonl]).to eq(
        format: :jsonl, lane: :host, available: true,
        shape: "jsonl-record-stream", refused_clause: nil
      )
      expect(by_format[:yamls][:lane]).to eq(:yeptris)
      expect(by_format[:yamls][:available]).to be(true)
      expect(by_format[:yamls][:shape]).to eq("yaml-document-stream")

      expect(by_format[:xml]).to eq(
        format: :xml, lane: :leptris, available: false,
        shape: "xml-record-element-stream",
        refused_clause: "stream.lane-unavailable"
      )
      %i[json yaml toml hash].each do |format|
        expect(by_format[format][:available]).to be(false)
        expect(by_format[format][:shape]).to eq("single-document")
        expect(by_format[format][:refused_clause]).to eq(
          "stream.full-tree-required",
        )
      end
    end

    it "enumerates the streaming refusal clauses" do
      clauses = described_class.stream_refusal_clauses
      ids = clauses.map { |clause| clause[:id] }
      expect(ids).to contain_exactly(
        "stream.full-tree-required",
        "stream.lane-unavailable",
        "stream.xml.unsupported-root-content",
        "stream.xml.wrapper-emit",
      )
      expect(clauses).to all(include(:id, :message))
    end
  end

  describe "CancelToken" do
    it "starts uncancelled and records cancellation" do
      token = described_class::CancelToken.new
      expect(token.cancelled?).to be(false)
      expect(token.to_s).to include("cancelled=false")
      expect(token.cancel).to be(true)
      expect(token.cancelled?).to be(true)
      expect(token.inspect).to include("cancelled=true")
    end
  end

  describe "plan registration and options" do
    it "registers streaming plan formats" do
      jsonl = register_record(format: :jsonl)
      yamls = register_record(format: :yamls)
      expect(jsonl.format).to eq(:jsonl)
      expect(yamls.format).to eq(:yamls)
      expect(jsonl.plan_id).to eq("record@default")
    end

    it "rejects unknown options and invalid bound values" do
      handle = register_record
      expect do
        described_class.stream_read(handle, "")
      end.to raise_error(ArgumentError, /stream_read requires a block/)
      expect do
        described_class.stream_read(handle, "", nonsense: 1) { |_record| nil }
      end.to raise_error(ArgumentError, /unknown stream option/)
      expect do
        described_class.stream_read(handle, "", max_records: -1) do |_record|
          nil
        end
      end.to raise_error(ArgumentError, /non-negative Integer/)
      expect do
        described_class.stream_write(
          handle, [], StringIO.new, { model: String }
        )
      end.to raise_error(ArgumentError, /unknown stream option/)
    end
  end

  describe "JSONL reading" do
    it "yields records in order and reports bounded stats" do
      handle = register_record
      seen = []
      warnings = []
      stats = described_class.stream_read(
        handle, StreamSpecFixtures.jsonl_input,
        on_warning: ->(message) { warnings << message }
      ) do |record|
        expect(record).to be_a(described_class::ModelValue)
        seen << record[:id]
      end

      expect(seen).to eq(%w[1 2])
      expect(warnings).to be_empty
      expect(stats).to include(
        records: 2, skipped: 0,
        input_bytes: StreamSpecFixtures.jsonl_input.bytesize,
        output_bytes: 0, stopped: false
      )
      expect(stats[:peak_record_bytes]).to be_positive
      expect(stats[:elapsed_ms]).to be_a(Integer)
    end

    it "constructs real model instances when a model class is given" do
      handle = register_record
      records = []
      reported = nil
      described_class.stream_read(
        handle,
        %({"id":"1","code":"A","title":"one","note":"extra"}),
        model: StreamSpecFixtures::Record,
        on_warning: ->(message) { reported = message },
      ) do |record|
        records << record
      end

      expect(reported).to be_nil
      expect(records.length).to eq(1)
      record = records.first
      expect(record).to be_a(StreamSpecFixtures::Record)
      expect([record.id, record.code, record.title]).to eq(%w[1 A one])
      expect(record.extra).to eq("note" => "extra")
    end

    it "stops on :stop with backpressure and reports stopped" do
      handle = register_record
      seen = []
      stats = described_class.stream_read(
        handle, StreamSpecFixtures.jsonl_input
      ) do |record|
        seen << record[:id]
        :stop
      end
      expect(seen).to eq(["1"])
      expect(stats[:records]).to eq(1)
      expect(stats[:stopped]).to be(true)
    end

    it "skips blank and malformed lines with warnings" do
      handle = register_record
      input = <<~JSONL
        {"id":"1","code":"A","title":"one"}

        not json
        {"id":"2","code":"B","title":"two"}
      JSONL
      seen = []
      warnings = []
      stats = described_class.stream_read(
        handle, input, on_warning: ->(message) { warnings << message }
      ) { |record| seen << record[:id] }

      expect(seen).to eq(%w[1 2])
      expect(stats[:records]).to eq(2)
      expect(stats[:skipped]).to eq(1)
      expect(warnings.length).to eq(1)
      expect(warnings.first).to include("Skipping invalid line:")
    end

    it "rejects invalid UTF-8 input with a StreamInputError" do
      handle = register_record
      input = "{\"id\":\"\xFF\"}\n".b
      expect do
        described_class.stream_read(handle, input) { |_record| nil }
      end.to raise_error(described_class::StreamInputError, /not valid UTF-8/)
    end

    it "enforces max_records" do
      handle = register_record
      seen = []
      error = nil
      begin
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, max_records: 1
        ) { |record| seen << record[:id] }
      rescue described_class::StreamBoundsError => e
        error = e
      end
      expect(seen).to eq(["1"])
      expect(error).to be_a(described_class::StreamBoundsError)
      expect(error.rule).to eq("stream.max_records")
      expect(error.message).to include("max_records")
    end

    it "enforces max_record_bytes before delivering a record" do
      handle = register_record
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, max_record_bytes: 8
        ) { |_record| nil }
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_record_bytes")
      end
    end

    it "enforces max_total_bytes" do
      handle = register_record
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, max_total_bytes: 4
        ) { |_record| nil }
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_total_bytes")
      end
    end

    it "enforces max_duration_ms" do
      handle = register_record
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, max_duration_ms: 0
        ) { |_record| nil }
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_duration")
      end
    end
  end

  describe "JSONL reading from Ruby IO" do
    it "reads a StringIO source incrementally" do
      handle = register_record
      source = StringIO.new(StreamSpecFixtures.jsonl_input)
      seen = []
      stats = described_class.stream_read(handle, source) do |record|
        seen << record[:id]
      end
      expect(seen).to eq(%w[1 2])
      expect(stats[:records]).to eq(2)
      expect(stats[:input_bytes]).to eq(StreamSpecFixtures.jsonl_input.bytesize)
    end

    it "reassembles lines across readpartial chunks byte for byte" do
      handle = register_record
      title = "z" * (200 * 1024)
      input = JSON.generate(id: "1", code: "A", title: title)
      seen = []
      described_class.stream_read(
        handle, StringIO.new(input)
      ) { |record| seen << record[:title] }
      expect(seen).to eq([title])
      expect(seen.first.bytesize).to eq(title.bytesize)
    end

    it "reads a real File opened in binary mode" do
      handle = register_record
      Tempfile.create(["lutaml-stream", ".jsonl"]) do |file|
        file.binmode
        file.write("#{StreamSpecFixtures.jsonl_input}\n")
        file.flush
        file.rewind
        seen = []
        described_class.stream_read(handle, file) do |record|
          seen << record[:id]
        end
        expect(seen).to eq(%w[1 2])
      end
    end

    it "accepts a source implementing only one-argument readpartial" do
      handle = register_record
      seen = []
      described_class.stream_read(
        handle, StreamSpecFixtures::OneArgReader.new(StreamSpecFixtures.jsonl_input)
      ) { |record| seen << record[:id] }
      expect(seen).to eq(%w[1 2])
    end

    it "survives GC compaction between records with a pinned IO source" do
      handle = register_record
      seen = []
      described_class.stream_read(
        handle, StringIO.new(StreamSpecFixtures.jsonl_input)
      ) do |record|
        seen << record[:id]
        GC.compact if GC.respond_to?(:compact)
      end
      expect(seen).to eq(%w[1 2])
    end

    it "re-raises the original Ruby exception from a failing source" do
      handle = register_record
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures::FailingReader.new("boom")
        ) { |_record| nil }
      end.to raise_error(IOError, "boom")
    end

    it "rejects a source without readpartial or read" do
      handle = register_record
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures::EmptySource.new
        ) { |_record| nil }
      end.to raise_error(ArgumentError, /readpartial or read/)
    end
  end

  describe "cancellation" do
    it "raises when the token is already cancelled" do
      handle = register_record
      token = described_class::CancelToken.new
      token.cancel
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, cancel: token
        ) { |_record| nil }
      end.to raise_error(described_class::StreamCancelledError) do |error|
        expect(error.rule).to eq("stream.cancelled")
      end
    end

    it "stops at the next record boundary after an in-block cancel" do
      handle = register_record
      token = described_class::CancelToken.new
      seen = []
      expect do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, cancel: token
        ) do |record|
          seen << record[:id]
          token.cancel
        end
      end.to raise_error(described_class::StreamCancelledError)
      expect(seen).to eq(["1"])
    end

    it "stops when another thread cancels a blocked stream" do
      handle = register_record
      token = described_class::CancelToken.new
      entered = Queue.new
      release = Queue.new
      seen = []
      worker = Thread.new do
        described_class.stream_read(
          handle, StreamSpecFixtures.jsonl_input, cancel: token
        ) do |record|
          seen << record[:id]
          entered << true
          release.pop
        end
      rescue described_class::StreamCancelledError => e
        e
      end
      entered.pop
      token.cancel
      release << true
      expect(worker.value).to be_a(described_class::StreamCancelledError)
      expect(seen).to eq(["1"])
    end
  end

  describe "JSONL writing" do
    it "emits records in order with byte parity against emit_kv_json" do
      handle = register_record
      records = StreamSpecFixtures.jsonl_lines
      sink = StringIO.new
      stats = described_class.stream_write(handle, records, sink)
      expected = records.map do |record|
        described_class.emit_kv_json(handle, record)
      end.join("\n")

      expect(sink.string).to eq(expected)
      expect(sink.string).not_to end_with("\n")
      expect(stats).to include(
        records: 2, skipped: 0, input_bytes: 0,
        output_bytes: expected.bytesize, stopped: false
      )
    end

    it "preserves unmapped complement keys in row order" do
      handle = register_record
      records = [
        { id: "1", code: "A", title: "one" },
        { id: "2", code: "B", title: "two", extra: { "note" => "kept" } },
      ]
      sink = StringIO.new
      described_class.stream_write(handle, records, sink)
      expect(sink.string).to eq(
        [
          '{"id":"1","code":"A","title":"one"}',
          '{"id":"2","code":"B","title":"two","note":"kept"}',
        ].join("\n"),
      )
    end

    it "accepts a lazy Enumerator of records" do
      handle = register_record
      records = Enumerator.new do |yielder|
        StreamSpecFixtures.jsonl_lines.each { |line| yielder << line }
      end
      sink = StringIO.new
      stats = described_class.stream_write(handle, records, sink)
      expect(stats[:records]).to eq(2)
      expect(sink.string).to eq(StreamSpecFixtures.jsonl_input)
    end

    it "enforces max_record_bytes without writing the record" do
      handle = register_record
      sink = StringIO.new
      expect do
        described_class.stream_write(
          handle, [{ id: "1", code: "A", title: "x" * 100 }], sink,
          max_record_bytes: 16
        )
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_record_bytes")
      end
      expect(sink.string).to eq("")
    end

    it "enforces max_records after writing the allowed records" do
      handle = register_record
      sink = StringIO.new
      expect do
        described_class.stream_write(
          handle, StreamSpecFixtures.jsonl_lines, sink, max_records: 1
        )
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
      expect(sink.string).to eq(
        described_class.emit_kv_json(handle, StreamSpecFixtures.jsonl_lines[0]),
      )
    end

    it "re-raises the original Ruby exception from a failing sink" do
      handle = register_record
      expect do
        described_class.stream_write(
          handle, StreamSpecFixtures.jsonl_lines,
          StreamSpecFixtures::FailingWriter.new
        )
      end.to raise_error(IOError, "write failed")
    end

    it "emits model instances through the plan" do
      handle = register_record
      instance = StreamSpecFixtures::Record.new(
        id: "1", code: "A", title: "one",
      )
      sink = StringIO.new
      described_class.stream_write(handle, [instance], sink)
      expect(sink.string).to eq(
        described_class.emit_kv_json(handle, instance),
      )
    end
  end

  describe "YAMLS reading and writing" do
    let(:yamls) do
      <<~YAMLS.strip
        ---
        id: "1"
        code: "A"
        title: one
        ---
        id: "2"
        code: "B"
        title: two
      YAMLS
    end

    it "reads YAML stream documents in order" do
      handle = register_record(format: :yamls)
      seen = []
      stats = described_class.stream_read(handle, yamls) do |record|
        seen << [record[:id], record[:code], record[:title]]
      end
      expect(seen).to eq([%w[1 A one], %w[2 B two]])
      expect(stats[:records]).to eq(2)
      expect(stats[:input_bytes]).to eq(yamls.bytesize)
    end

    it "writes YAML documents and round-trips them byte for byte" do
      handle = register_record(format: :yamls)
      first = StringIO.new
      described_class.stream_write(
        handle, StreamSpecFixtures.jsonl_lines, first
      )
      output = first.string
      expect(output).to start_with("---\n")
      expect(output).not_to end_with("\n")

      second = StringIO.new
      stats = described_class.stream_roundtrip(
        handle, output, second
      )
      expect(second.string).to eq(output)
      expect(stats[:records]).to eq(2)
      expect(stats[:output_bytes]).to eq(output.bytesize)
    end

    it "skips an invalid YAML document with a warning" do
      handle = register_record(format: :yamls)
      input = <<~YAMLS
        ---
        id: "1"
        code: "A"
        title: one
        ---
        invalid: [
        ---
        id: "2"
        code: "B"
        title: two
      YAMLS
      seen = []
      warnings = []
      stats = described_class.stream_read(
        handle, input, on_warning: ->(message) { warnings << message }
      ) { |record| seen << record[:id] }
      expect(seen).to eq(%w[1 2])
      expect(stats[:skipped]).to eq(1)
      expect(warnings.first).to include("Skipping invalid yaml")
    end

    it "enforces max_total_bytes before parsing" do
      handle = register_record(format: :yamls)
      expect do
        described_class.stream_read(handle, yamls, max_total_bytes: 4) do |_r|
          nil
        end
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_total_bytes")
      end
    end
  end

  describe "stream_roundtrip" do
    it "pipes a String source to a Ruby sink with batch-parity bytes" do
      handle = register_record
      sink = StringIO.new
      stats = described_class.stream_roundtrip(
        handle, StreamSpecFixtures.jsonl_input, sink
      )
      expect(sink.string).to eq(StreamSpecFixtures.jsonl_input)
      expect(stats).to include(
        records: 2, skipped: 0,
        input_bytes: StreamSpecFixtures.jsonl_input.bytesize,
        output_bytes: StreamSpecFixtures.jsonl_input.bytesize,
        stopped: false
      )
      expect(stats[:peak_record_bytes]).to be_positive
    end

    it "pipes File to File incrementally and preserves bytes" do
      handle = register_record
      Tempfile.create(["lutaml-stream-in", ".jsonl"]) do |source|
        Tempfile.create(["lutaml-stream-out", ".jsonl"]) do |target|
          source.binmode
          target.binmode
          source.write(StreamSpecFixtures.jsonl_input)
          source.flush
          source.rewind
          stats = described_class.stream_roundtrip(handle, source, target)
          target.flush
          target.rewind
          expect(target.read).to eq(StreamSpecFixtures.jsonl_input)
          expect(stats[:records]).to eq(2)
          expect(stats[:output_bytes]).to eq(
            StreamSpecFixtures.jsonl_input.bytesize,
          )
        end
      end
    end

    it "flushes the final record without a trailing separator" do
      handle = register_record
      sink = StringIO.new
      described_class.stream_roundtrip(
        handle, '{"id":"1","code":"A","title":"one"}', sink
      )
      expect(sink.string).to eq('{"id":"1","code":"A","title":"one"}')
    end

    it "re-raises source and sink Ruby exceptions" do
      handle = register_record
      expect do
        described_class.stream_roundtrip(
          handle, StreamSpecFixtures::FailingReader.new("in boom"), StringIO.new
        )
      end.to raise_error(IOError, "in boom")
      expect do
        described_class.stream_roundtrip(
          handle, StreamSpecFixtures.jsonl_input,
          StreamSpecFixtures::FailingWriter.new
        )
      end.to raise_error(IOError, "write failed")
    end

    it "applies bounds to the round trip" do
      handle = register_record
      expect do
        described_class.stream_roundtrip(
          handle, StreamSpecFixtures.jsonl_input, StringIO.new,
          max_records: 1
        )
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
    end
  end

  describe "refusal clauses" do
    it "refuses single-document plans with stream.full-tree-required" do
      handle = register_record(format: :json)
      expect do
        described_class.stream_read(handle, "{}") { |_record| nil }
      end.to raise_error(described_class::StreamRefusalError) do |error|
        expect(error.clause).to eq("stream.full-tree-required")
        expect(error.message).to include(
          "refused clause stream.full-tree-required",
        )
      end
      expect do
        described_class.stream_write(handle, [], StringIO.new)
      end.to raise_error(described_class::StreamRefusalError) do |error|
        expect(error.clause).to eq("stream.full-tree-required")
      end
      expect do
        described_class.stream_roundtrip(handle, "{}", StringIO.new)
      end.to raise_error(described_class::StreamRefusalError) do |error|
        expect(error.clause).to eq("stream.full-tree-required")
      end
    end
  end

  describe "GVL release" do
    it "lets other Ruby threads run while pure-Rust hydration runs" do
      handle = register_record
      title = "x" * (4 * 1024 * 1024)
      input = JSON.generate(id: "1", code: "A", title: title)
      ready = Queue.new
      counter = 0
      stop = false
      monitor = Thread.new do
        ready << true
        until stop
          counter += 1
          Thread.pass
        end
      end
      ready.pop
      counter = 0
      observed = 0
      described_class.stream_read(handle, input) do |_record|
        observed = counter
      end
      stop = true
      monitor.join
      expect(observed).to be_positive
    end

    it "lets other Ruby threads run while pure-Rust emission runs" do
      handle = register_record
      title = "x" * (4 * 1024 * 1024)
      ready = Queue.new
      counter = 0
      stop = false
      monitor = Thread.new do
        ready << true
        until stop
          counter += 1
          Thread.pass
        end
      end
      ready.pop
      counter = 0
      sink = StreamSpecFixtures::ObservingSink.new(-> { counter })
      described_class.stream_write(
        handle, [{ id: "1", code: "A", title: title }], sink
      )
      stop = true
      monitor.join
      expect(sink.observed_counter).to be_positive
      expect(sink.bytes.bytesize).to be > 4 * 1024 * 1024
    end
  end
end
