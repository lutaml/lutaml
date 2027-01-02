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

  def xml_plan
    {
      plan_version: 1,
      plans: {
        "record@default" => {
          plan_version: 1,
          format: "xml",
          model: "Record",
          register: "default",
          root: "record",
          rows: [
            { kind: "attribute", attribute: "id", spelling: ["id"],
              type: "string" },
            { kind: "scalar", attribute: "code", spelling: ["code"],
              type: "string" },
            { kind: "scalar", attribute: "title", spelling: ["title"],
              type: "string" },
          ],
        },
      },
    }
  end

  class XmlRecord < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :code, :string
    attribute :title, :string

    xml do
      element "record"
      map_attribute "id", to: :id
      map_element "code", to: :code
      map_element "title", to: :title
    end
  end

  # A real source that yields small readpartial chunks, splitting XML tokens
  # and multi-byte UTF-8 sequences across chunk boundaries.
  class ChunkedReader
    def initialize(data, chunk)
      @bytes = data.b
      @position = 0
      @chunk = chunk
    end

    def readpartial(_size)
      raise EOFError if @position >= @bytes.bytesize

      out = @bytes.byteslice(@position, @chunk)
      @position += out.bytesize
      out
    end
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
      expect(capabilities).to include(
        :stream, :stream_jsonl, :stream_yamls, :stream_xml,
      )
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
        format: :xml, lane: :leptris, available: true,
        shape: "xml-record-element-stream",
        refused_clause: nil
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

  describe "XML streaming" do
    let(:wrapper) do
      '<records><record id="1"><code>A</code><title>one</title></record>' \
        '<record id="2"><code>B</code><title>two</title></record></records>'
    end

    let(:expected_lines) do
      [
        '<record id="1"><code>A</code><title>one</title></record>',
        '<record id="2"><code>B</code><title>two</title></record>',
      ]
    end

    def register_xml_record
      described_class.register_plan(
        "Record", :xml, "default", 1, StreamSpecFixtures.xml_plan
      )
    end

    def xml_record(id, code, title)
      StreamSpecFixtures::XmlRecord.new(id: id, code: code, title: title)
    end

    it "hydrates wrapper records identically to batch hydrate_xml" do
      handle = register_xml_record
      records = []
      stats = described_class.stream_read(
        handle, wrapper, model: StreamSpecFixtures::XmlRecord
      ) { |record| records << record }

      expect(records.map { |r| [r.id, r.code, r.title] })
        .to eq([%w[1 A one], %w[2 B two]])
      expect(stats).to include(
        records: 2, skipped: 0, input_bytes: wrapper.bytesize,
        output_bytes: 0, stopped: false
      )
      expect(stats[:peak_record_bytes]).to be_positive
      expect(stats[:metrics]).to include(
        records_hydrated: 2, records_delivered: 2,
        input_bytes: wrapper.bytesize
      )
      expect(stats[:metrics][:events]).to be_positive
      expect(stats[:metrics][:elements]).to be >= 7

      expected = expected_lines.map do |line|
        instance = described_class.hydrate_xml(
          handle, line, StreamSpecFixtures::XmlRecord
        )
        [instance.id, instance.code, instance.title]
      end
      expect(records.map { |r| [r.id, r.code, r.title] }).to eq(expected)
    end

    it "hydrates wrapper records into ModelValue records" do
      handle = register_xml_record
      seen = []
      stats = described_class.stream_read(handle, wrapper) do |record|
        seen << [record[:id], record[:code], record[:title]]
      end
      expect(seen).to eq([%w[1 A one], %w[2 B two]])
      expect(stats[:records]).to eq(2)
    end

    it "reads XML from a Ruby IO across one-byte chunk boundaries" do
      handle = register_xml_record
      utf8 = '<records><record id="1"><code>A</code>' \
             "<title>café — 日本語 😀</title></record></records>"
      expected = [["1", "A", "café — 日本語 😀"]]
      seen = []
      stats = described_class.stream_read(
        handle,
        StreamSpecFixtures::ChunkedReader.new(utf8, 1),
        model: StreamSpecFixtures::XmlRecord,
      ) { |record| seen << [record.id, record.code, record.title] }

      expect(seen).to eq(expected)
      expect(stats[:records]).to eq(1)
      expect(stats[:input_bytes]).to eq(utf8.bytesize)
      expect(stats[:metrics][:input_bytes]).to eq(utf8.bytesize)
    end

    it "reads XML from a File source" do
      handle = register_xml_record
      Tempfile.create(["lutaml-stream", ".xml"]) do |file|
        file.binmode
        file.write(wrapper)
        file.flush
        file.rewind
        seen = []
        described_class.stream_read(
          handle, file, model: StreamSpecFixtures::XmlRecord
        ) { |record| seen << record.id }
        expect(seen).to eq(%w[1 2])
      end
    end

    it "rejects malformed XML with a StreamInputError" do
      handle = register_xml_record
      expect do
        described_class.stream_read(
          handle, '<records><record id="1">'
        ) { |_record| nil }
      end.to raise_error(
        described_class::StreamInputError, /invalid stream input|xml parse/
      )
    end

    it "refuses unsupported root content with its named clause" do
      handle = register_xml_record
      expect do
        described_class.stream_read(
          handle,
          '<records version="1"><record id="1"><code>A</code>' \
            '<title>one</title></record></records>',
        ) { |_record| nil }
      end.to raise_error(described_class::StreamRefusalError) do |error|
        expect(error.clause).to eq("stream.xml.unsupported-root-content")
      end
    end

    it "enforces XML read bounds and cancellation" do
      handle = register_xml_record
      seen = []
      expect do
        described_class.stream_read(handle, wrapper, max_records: 1) do |rec|
          seen << rec[:id]
        end
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
      expect(seen).to eq(["1"])

      expect do
        described_class.stream_read(handle, wrapper, max_record_bytes: 4) do |_r|
          nil
        end
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_record_bytes")
      end

      expect do
        described_class.stream_read(handle, wrapper, max_total_bytes: 4) do |_r|
          nil
        end
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_total_bytes")
      end

      expect do
        described_class.stream_read(handle, wrapper, max_duration_ms: 0) do |_r|
          nil
        end
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_duration")
      end

      token = described_class::CancelToken.new
      token.cancel
      expect do
        described_class.stream_read(handle, wrapper, cancel: token) do |_r|
          nil
        end
      end.to raise_error(described_class::StreamCancelledError)

      token2 = described_class::CancelToken.new
      cancelled = []
      expect do
        described_class.stream_read(handle, wrapper, cancel: token2) do |rec|
          cancelled << rec[:id]
          token2.cancel
        end
      end.to raise_error(described_class::StreamCancelledError)
      expect(cancelled).to eq(["1"])
    end

    it "writes standalone record documents byte for byte" do
      handle = register_xml_record
      records = [xml_record("1", "A", "one"), xml_record("2", "B", "two")]
      sink = StringIO.new
      stats = described_class.stream_write(handle, records, sink)

      expect(sink.string).to eq(expected_lines.join("\n"))
      expect(sink.string).not_to end_with("\n")
      expect(stats).to include(
        records: 2, input_bytes: 0,
        output_bytes: expected_lines.join("\n").bytesize, stopped: false
      )
      expect(stats[:metrics]).to include(
        records: 2, output_bytes: expected_lines.join("\n").bytesize
      )
      expect(stats[:metrics][:serialize_nanos]).to be_a(Integer)
      expect(stats[:metrics][:emit_nanos]).to be_a(Integer)

      emitted = sink.string.split("\n").map do |line|
        instance = described_class.hydrate_xml(
          handle, line, StreamSpecFixtures::XmlRecord
        )
        [instance.id, instance.code, instance.title]
      end
      expect(emitted).to eq([%w[1 A one], %w[2 B two]])
    end

    it "re-emits ModelValue records hydrated by stream_read" do
      handle = register_xml_record
      hydrated = []
      described_class.stream_read(handle, wrapper) { |record| hydrated << record }
      sink = StringIO.new
      stats = described_class.stream_write(handle, hydrated, sink)
      expect(sink.string).to eq(expected_lines.join("\n"))
      expect(stats[:records]).to eq(2)
    end

    it "rejects non-model records for XML emission" do
      handle = register_xml_record
      expect do
        described_class.stream_write(handle, [{ id: "1" }], StringIO.new)
      end.to raise_error(ArgumentError, /Serialize instances or .*ModelValue/)
    end

    it "round-trips wrapper XML into standalone documents from Ruby IO" do
      handle = register_xml_record
      sink = StringIO.new
      stats = described_class.stream_roundtrip(
        handle, StringIO.new(wrapper), sink
      )
      expect(sink.string).to eq(expected_lines.join("\n"))
      expect(stats).to include(
        records: 2, input_bytes: wrapper.bytesize,
        output_bytes: expected_lines.join("\n").bytesize, stopped: false
      )
      expect(stats[:metrics][:reader]).to include(records_hydrated: 2)
      expect(stats[:metrics][:writer]).to include(records: 2)
    end

    it "enforces XML round-trip bounds and re-raises Ruby IO errors" do
      handle = register_xml_record
      expect do
        described_class.stream_roundtrip(
          handle, wrapper, StringIO.new, max_records: 1
        )
      end.to raise_error(described_class::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
      expect do
        described_class.stream_roundtrip(
          handle, StreamSpecFixtures::FailingReader.new("xml in boom"),
          StringIO.new
        )
      end.to raise_error(IOError, "xml in boom")
      expect do
        described_class.stream_roundtrip(
          handle, wrapper, StreamSpecFixtures::FailingWriter.new
        )
      end.to raise_error(IOError, "write failed")
    end

    describe "XML event stream" do
      let(:rich) do
        '<records version="1"><record id="1"><title>a &amp; b</title>' \
          '<![CDATA[x<y]]><!-- c --><?pi data?></record></records>'
      end

      it "streams events in document order with counters" do
        events = []
        stats = described_class.stream_events(rich) { |event| events << event }

        expect(events.first).to eq(type: :start_document)
        expect(events.last).to eq(type: :end_document)
        start = events.find do |event|
          event[:type] == :start_element && event[:name] == "records"
        end
        expect(start[:attributes]).to eq("version" => "1")
        expect(start[:namespaces]).to eq([])
        record = events.find do |event|
          event[:type] == :start_element && event[:name] == "record"
        end
        expect(record[:attributes]).to eq("id" => "1")
        expect(events).to include(
          type: :text, text: "a & b"
        )
        expect(events).to include(
          type: :cdata, text: "x<y"
        )
        expect(events).to include(
          type: :comment, text: " c "
        )
        expect(events).to include(
          type: :processing_instruction, target: "pi", data: "data"
        )

        expect(stats).to include(
          events: events.length,
          start_elements: 3,
          end_elements: 3,
          text_events: 1,
          cdata_events: 1,
          comment_events: 1,
          processing_instruction_events: 1,
          input_bytes: rich.bytesize,
          max_depth: 3,
          stopped: false
        )
        expect(stats[:peak_event_bytes]).to be_positive
      end

      it "reads events from a Ruby IO across chunk boundaries" do
        events = []
        stats = described_class.stream_events(
          StreamSpecFixtures::ChunkedReader.new(
            '<records><record id="1"><title>café 😀</title></record></records>',
            1,
          )
        ) { |event| events << event }
        text = events.select { |event| event[:type] == :text }
                     .map { |event| event[:text] }.join
        expect(text).to eq("café 😀")
        expect(stats[:start_elements]).to eq(3)
        expect(stats[:max_depth]).to eq(3)
      end

      it "stops on :stop with backpressure reporting" do
        seen = []
        stats = described_class.stream_events(rich) do |event|
          seen << event
          :stop if event[:type] == :start_element && event[:name] == "record"
        end
        expect(stats[:stopped]).to be(true)
        expect(stats[:events]).to eq(seen.length)
        expect(seen.last[:type]).to eq(:start_element)
        expect(seen.last[:name]).to eq("record")
      end

      it "enforces event bounds, cancellation and malformed input" do
        expect do
          described_class.stream_events(rich, max_records: 2) { |_e| nil }
        end.to raise_error(described_class::StreamBoundsError) do |error|
          expect(error.rule).to eq("stream.max_records")
        end
        expect do
          described_class.stream_events(rich, max_record_bytes: 3) { |_e| nil }
        end.to raise_error(described_class::StreamBoundsError) do |error|
          expect(error.rule).to eq("stream.max_record_bytes")
        end
        token = described_class::CancelToken.new
        token.cancel
        expect do
          described_class.stream_events(rich, cancel: token) { |_e| nil }
        end.to raise_error(described_class::StreamCancelledError)
        expect do
          described_class.stream_events('<records><record id="1">') { |_e| nil }
        end.to raise_error(described_class::StreamInputError)
      end

      it "visits events through the push visitor with the same counters" do
        left = []
        left_stats = described_class.stream_events(rich) do |event|
          left << event
        end
        right = []
        right_stats = described_class.visit_xml_events(rich) do |event|
          right << event
        end
        expect(right).to eq(left)
        expect(right_stats).to eq(left_stats)

        stopped = []
        stats = described_class.visit_xml_events(rich) do |event|
          stopped << event
          :stop if event[:type] == :start_element && event[:name] == "record"
        end
        expect(stats[:stopped]).to be(true)
        expect(stats[:events]).to eq(stopped.length)

        expect do
          described_class.visit_xml_events(rich) do |_event|
            raise IOError, "block boom"
          end
        end.to raise_error(IOError, "block boom")

        expect do
          described_class.visit_xml_events('<records><record id="1">') do |_e|
            nil
          end
        end.to raise_error(described_class::StreamInputError)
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
