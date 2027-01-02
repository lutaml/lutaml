# frozen_string_literal: true

require "spec_helper"
require "digest"
require "stringio"
require "tempfile"

module NativeStreamSpec
  class Address < Lutaml::Model::Serializable
    attribute :city, :string

    json { map "city", to: :city }
    yaml { map "city", to: :city }
  end

  class Person < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :age, :integer
    attribute :address, Address

    json do
      map "full_name", to: :name
      map "age", to: :age
      map "address", to: :address
    end
    yaml do
      map "full_name", to: :name
      map "age", to: :age
      map "address", to: :address
    end
  end

  class Directory < Lutaml::Model::Collection
    instances :persons, Person

    jsonl { map_instances to: :persons }
    yamls { map_instances to: :persons }
  end

  class ExtraPerson < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :extra, :hash

    json do
      map "full_name", to: :name
      map_unmapped to: :extra
    end
    yaml do
      map "full_name", to: :name
      map_unmapped to: :extra
    end
  end

  class ExtraDirectory < Lutaml::Model::Collection
    instances :persons, ExtraPerson

    jsonl { map_instances to: :persons }
    yamls { map_instances to: :persons }
  end

  class Plain < Lutaml::Model::Serializable
    attribute :name, :string

    json { map "name", to: :name }
  end

  class CustomInitialize < Lutaml::Model::Serializable
    attribute :name, :string

    attr_reader :initialized

    json { map "name", to: :name }
    jsonl { map "name", to: :name }

    def initialize(attrs = {}, options = {})
      @initialized = true
      super
    end
  end

  class CustomDirectory < Lutaml::Model::Collection
    instances :items, CustomInitialize

    jsonl { map_instances to: :items }
  end

  class CustomNew < Lutaml::Model::Serializable
    attribute :name, :string

    json { map "name", to: :name }
    jsonl { map "name", to: :name }

    def self.new(**attrs)
      super
    end
  end

  class CustomNewDirectory < Lutaml::Model::Collection
    instances :items, CustomNew

    jsonl { map_instances to: :items }
  end

  class XmlRecord < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      root "record"
      map_element "name", to: :name
    end
  end

  class XmlDirectory < Lutaml::Model::Collection
    instances :records, XmlRecord

    xml do
      element "records"
      map_element "record", to: :records
    end
  end

  # A real source yielding tiny readpartial chunks, splitting XML tokens and
  # multi-byte UTF-8 sequences across chunk boundaries.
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

  XML_INPUT = <<~XML.strip.freeze
    <records><record><name>one</name></record><record><name>two</name></record></records>
  XML

  JSONL_INPUT = <<~JSONL.strip.freeze
    {"full_name":"John","age":30,"address":{"city":"New York"}}
    {"full_name":"Jane","age":25,"address":{"city":"London"}}
  JSONL

  YAMLS_INPUT = <<~YAMLS.strip.freeze
    ---
    full_name: John
    age: 30
    address:
      city: New York
    ---
    full_name: Jane
    age: 25
    address:
      city: London
  YAMLS

  class PolyBase < Lutaml::Model::Serializable
    attribute :kind, :string
    attribute :name, :string

    json do
      map "kind", to: :kind
      map "name", to: :name
    end
  end

  class PolyDog < PolyBase
    attribute :weight, :float

    json do
      map "kind", to: :kind
      map "name", to: :name
      map "weight", to: :weight
    end
  end

  class PolyZoo < Lutaml::Model::Serializable
    attribute :animal, PolyBase

    json do
      map "animal", to: :animal, polymorphic: {
        attribute: "kind",
        class_map: { "dog" => "NativeStreamSpec::PolyDog" },
      }
    end
  end

  class PolyDirectory < Lutaml::Model::Collection
    instances :items, PolyZoo

    jsonl { map_instances to: :items }
  end

  class PolyClassBase < Lutaml::Model::Serializable
    attribute :_class, :string, polymorphic_class: true
    attribute :name, :string

    json do
      map "_class", to: :_class, polymorphic_map: {
        "NativeStreamSpec::PolyClassDog" => "NativeStreamSpec::PolyClassDog",
        "NativeStreamSpec::PolyClassBase" => "NativeStreamSpec::PolyClassBase",
      }
      map "name", to: :name
    end
  end

  class PolyClassDog < PolyClassBase
    attribute :weight, :float

    json do
      map "_class", to: :_class
      map "name", to: :name
      map "weight", to: :weight
    end
  end

  class PolyClassHolder < Lutaml::Model::Serializable
    attribute :pet, PolyClassBase

    json { map "pet", to: :pet }
  end

  class PolyClassDirectory < Lutaml::Model::Collection
    instances :items, PolyClassHolder

    jsonl { map_instances to: :items }
  end

  class UnsupportedPolymorphic < Lutaml::Model::Serializable
    attribute :animals, :string, collection: true

    json do
      map "animals", to: :animals, polymorphic: true
    end
  end

  def self.person_tuple(record)
    [record.name, record.age, record.address&.city]
  end
end

RSpec.describe "Lutaml::Native streaming seam" do
  around do |example|
    lane = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      example.run
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
    end
  end

  before do
    Lutaml::Model::Config.native_kv_lane = :auto
    Lutaml::Model::Config.native_strict = false
    Lutaml::Native.clear_cached_plans!
  end

  def native_streaming?
    Lutaml::Native.plan_path_compatible? &&
      Lutaml::Native.capability?(:stream)
  end

  def ruby_lane_records(model_class, format, input)
    Lutaml::Model::Config.native_kv_lane = :ruby
    collection = model_class.public_send(:"from_#{format}", input)
    collection.to_a
  ensure
    Lutaml::Model::Config.native_kv_lane = :auto
  end

  def ruby_lane_output(model_class, format, input)
    Lutaml::Model::Config.native_kv_lane = :ruby
    collection = model_class.public_send(:"from_#{format}", input)
    collection.public_send(:"to_#{format}")
  ensure
    Lutaml::Model::Config.native_kv_lane = :auto
  end

  describe "capability probes" do
    it "advertises the streaming capabilities through the safe seam" do
      expect(Lutaml::Native.native_stream_capabilities).to be_an(Array)
      expect(Lutaml::Native.native_stream_refusal_clauses).to be_an(Array)
      expect([true, false].include?(Lutaml::Native.stream_available?(:jsonl)))
        .to be(true)
    end

    it "reports the compiled lanes when the extension is loaded" do
      skip "lutaml_rs extension is not available" unless native_streaming?

      expect(Lutaml::Native.capabilities).to include(
        :stream, :stream_jsonl, :stream_yamls, :stream_xml
      )
      expect(Lutaml::Native.stream_available?(:jsonl)).to be(true)
      expect(Lutaml::Native.stream_available?(:yamls)).to be(true)
      expect(Lutaml::Native.stream_available?(:json)).to be(false)
      expect(Lutaml::Native.stream_available?(:xml)).to be(true)
      expect(Lutaml::Native.stream_capability_for(:json)[:refused_clause])
        .to eq("stream.full-tree-required")
      expect(Lutaml::Native.stream_capability_for(:xml)).to include(
        lane: :leptris, available: true, shape: "xml-record-element-stream",
        refused_clause: nil
      )
    end
  end

  describe "native JSONL/YAMLS parity with the Ruby lane" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "hydrates JSONL records identically to the Ruby lane" do
      expected = ruby_lane_records(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT
      )

      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :jsonl,
        NativeStreamSpec::JSONL_INPUT
      )

      expect(stats[:lane]).to eq(:native)
      expect(stats[:fallback]).to be(false)
      expect(stats[:records]).to eq(2)
      expect(records).to all(be_a(NativeStreamSpec::Person))
      expect(records.map { |r| NativeStreamSpec.person_tuple(r) })
        .to eq(expected.map { |r| NativeStreamSpec.person_tuple(r) })
    end

    it "hydrates custom-initialize records on the native lane with constructor state" do
      input = %({"name":"a"}\n{"name":"b"})
      expected = ruby_lane_records(
        NativeStreamSpec::CustomDirectory, :jsonl, input
      )
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::CustomDirectory, :jsonl, input
      )
      expect(stats[:lane]).to eq(:native)
      expect(stats[:fallback]).to be(false)
      expect(records.map(&:name)).to eq(%w[a b])
      expect(records).to all(be_a(NativeStreamSpec::CustomInitialize))
      expect(records.map(&:initialized)).to eq([true, true])
      expect(expected.map(&:initialized)).to eq([true, true])

      expected_bytes = ruby_lane_output(
        NativeStreamSpec::CustomDirectory, :jsonl, input
      )
      output = Lutaml::Native.stream_emit_string(
        NativeStreamSpec::CustomDirectory, :jsonl, records
      )
      expect(output).to eq(expected_bytes)
    end

    it "emits byte-identical JSONL through the native lane" do
      expected_bytes = ruby_lane_output(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT
      )
      records, = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :jsonl,
        NativeStreamSpec::JSONL_INPUT
      )

      output = Lutaml::Native.stream_emit_string(
        NativeStreamSpec::Directory, :jsonl, records
      )
      expect(output).to eq(expected_bytes)

      sink = StringIO.new
      stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::Directory, :jsonl,
        NativeStreamSpec::JSONL_INPUT, sink
      )
      expect(sink.string).to eq(expected_bytes)
      expect(stats[:lane]).to eq(:native)
      expect(stats[:records]).to eq(2)
      expect(stats[:input_bytes]).to eq(NativeStreamSpec::JSONL_INPUT.bytesize)
      expect(stats[:output_bytes]).to eq(expected_bytes.bytesize)
    end

    it "accelerates Collection.from_jsonl and to_jsonl with byte parity" do
      expected_records = ruby_lane_records(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT
      )
      expected_bytes = ruby_lane_output(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT
      )

      directory = NativeStreamSpec::Directory.from_jsonl(
        NativeStreamSpec::JSONL_INPUT,
      )
      expect(directory.map { |r| NativeStreamSpec.person_tuple(r) })
        .to eq(expected_records.map { |r| NativeStreamSpec.person_tuple(r) })
      expect(directory.to_jsonl).to eq(expected_bytes)

      generation = Lutaml::Model::GlobalContext.context_generation
      handle = Lutaml::Native.resolve_plan(
        NativeStreamSpec::Person.name, :jsonl, nil, generation
      )
      expect(handle).to be_a(Lutaml::Native::PlanHandle)
      expect(handle.format).to eq(:jsonl)
    end

    it "preserves record complement fields through native JSONL" do
      input = '{"full_name":"John","age":30,"note":"kept"}'
      expected_records = ruby_lane_records(
        NativeStreamSpec::Directory, :jsonl, input
      )
      expected_bytes = ruby_lane_output(
        NativeStreamSpec::Directory, :jsonl, input
      )

      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :jsonl, input
      )
      expect(stats[:lane]).to eq(:native)
      expect(records.first.complement.unknown_fields)
        .to eq(expected_records.first.complement.unknown_fields)
      expect(
        Lutaml::Native.stream_emit_string(
          NativeStreamSpec::Directory, :jsonl, records
        ),
      ).to eq(expected_bytes)
    end

    it "preserves map_unmapped extras through native JSONL" do
      input = '{"full_name":"John","note":"kept"}'
      expected = ruby_lane_output(
        NativeStreamSpec::ExtraDirectory, :jsonl, input
      )
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::ExtraDirectory, :jsonl, input
      )
      expect(stats[:lane]).to eq(:native)
      expect(records.first.extra).to eq("note" => "kept")
      expect(
        Lutaml::Native.stream_emit_string(
          NativeStreamSpec::ExtraDirectory, :jsonl, records
        ),
      ).to eq(expected)
    end

    it "hydrates YAMLS documents identically to the Ruby lane" do
      expected = ruby_lane_records(
        NativeStreamSpec::Directory, :yamls, NativeStreamSpec::YAMLS_INPUT
      )
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :yamls, NativeStreamSpec::YAMLS_INPUT
      )
      expect(stats[:lane]).to eq(:native)
      expect(stats[:fallback]).to be(false)
      expect(stats[:records]).to eq(2)
      expect(records.map { |r| NativeStreamSpec.person_tuple(r) })
        .to eq(expected.map { |r| NativeStreamSpec.person_tuple(r) })
    end

    it "emits byte-identical YAMLS through the native lane" do
      expected_bytes = ruby_lane_output(
        NativeStreamSpec::Directory, :yamls, NativeStreamSpec::YAMLS_INPUT
      )
      records, = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :yamls, NativeStreamSpec::YAMLS_INPUT
      )
      expect(
        Lutaml::Native.stream_emit_string(
          NativeStreamSpec::Directory, :yamls, records
        ),
      ).to eq(expected_bytes)

      sink = StringIO.new
      stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::Directory, :yamls,
        NativeStreamSpec::YAMLS_INPUT, sink
      )
      expect(sink.string).to eq(expected_bytes)
      expect(stats[:lane]).to eq(:native)
      expect(stats[:records]).to eq(2)
    end

    it "accelerates Collection.from_yamls and to_yamls with byte parity" do
      expected_bytes = ruby_lane_output(
        NativeStreamSpec::Directory, :yamls, NativeStreamSpec::YAMLS_INPUT
      )
      directory = NativeStreamSpec::Directory.from_yamls(
        NativeStreamSpec::YAMLS_INPUT,
      )
      expect(directory.map { |r| NativeStreamSpec.person_tuple(r) })
        .to eq([["John", 30, "New York"], ["Jane", 25, "London"]])
      expect(directory.to_yamls).to eq(expected_bytes)
    end

    it "leaves skipped-record streams to the Ruby lane with Ruby diagnostics" do
      input = <<~JSONL
        {"full_name":"John","age":30}
        invalid json
        {"full_name":"Jane","age":25}
      JSONL
      expected = ruby_lane_records(NativeStreamSpec::Directory, :jsonl, input)

      directory = nil
      expect do
        directory = NativeStreamSpec::Directory.from_jsonl(input)
      end.to output(/Skipping invalid line/).to_stderr
      expect(directory.map { |r| NativeStreamSpec.person_tuple(r) })
        .to eq(expected.map { |r| NativeStreamSpec.person_tuple(r) })
    end
  end

  describe "native XML streaming" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    def batch_xml_records(input)
      NativeStreamSpec::XmlDirectory.from_xml(input).to_a
    end

    def batch_xml_output(names)
      wrapper = "<records>#{names.map { |name| "<record><name>#{name}</name></record>" }.join}</records>"
      NativeStreamSpec::XmlDirectory.from_xml(wrapper)
        .map { |record| record.to_xml(indent: 0) }.join("\n")
    end

    def batch_xml_events(input)
      doc = Lutaml::Xml.adapter.parse(input)
      events = []
      walk = lambda do |node|
        if node.respond_to?(:text?) && node.text?
          events << [:text, node.text.to_s]
        else
          attrs = node.attributes.transform_values(&:value)
          events << [:start, node.name.to_s, attrs]
          node.children.each { |child| walk.call(child) }
          events << [:end, node.name.to_s]
        end
      end
      walk.call(doc.root)
      events
    end

    def normalize_streamed_events(events)
      normalized = events.filter_map do |event|
        case event[:type]
        when :start_element
          [:start, event[:name], event[:attributes]]
        when :end_element
          [:end, event[:name]]
        when :text
          [:text, event[:text]]
        end
      end
      normalized.each_with_object([]) do |item, out|
        if item[0] == :text && out.last && out.last[0] == :text
          out[-1] = [:text, out.last[1] + item[1]]
        else
          out << item
        end
      end
    end

    it "hydrates wrapper records natively with batch parity" do
      expected = batch_xml_records(NativeStreamSpec::XML_INPUT)
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT
      )

      expect(stats[:lane]).to eq(:native)
      expect(stats[:fallback]).to be(false)
      expect(stats[:records]).to eq(2)
      expect(stats[:skipped]).to eq(0)
      expect(stats[:input_bytes]).to eq(
        NativeStreamSpec::XML_INPUT.bytesize,
      )
      expect(stats[:metrics]).to include(
        records_hydrated: 2, records_delivered: 2,
        input_bytes: NativeStreamSpec::XML_INPUT.bytesize
      )
      expect(stats[:metrics][:events]).to be_positive
      expect(stats[:metrics][:elements]).to be >= 5
      expect(records.map(&:name)).to eq(expected.map(&:name))
      expect(records.map(&:name)).to eq(%w[one two])

      by_record, rec_stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlRecord, :xml, NativeStreamSpec::XML_INPUT
      )
      expect(rec_stats[:lane]).to eq(:native)
      expect(rec_stats[:fallback]).to be(false)
      expect(by_record.map(&:name)).to eq(%w[one two])
    end

    it "emits and pipes standalone XML documents with batch parity" do
      records = batch_xml_records(NativeStreamSpec::XML_INPUT)
      expected = batch_xml_output(%w[one two])
      expect(expected).to eq(
        "<record><name>one</name></record>\n" \
        "<record><name>two</name></record>",
      )

      output = Lutaml::Native.stream_emit_string(
        NativeStreamSpec::XmlDirectory, :xml, records
      )
      expect(output).to eq(expected)
      expect(output).not_to end_with("\n")

      sink = StringIO.new
      stats = Lutaml::Native.stream_emit(
        NativeStreamSpec::XmlDirectory, :xml, records, sink
      )
      expect(sink.string).to eq(expected)
      expect(stats[:lane]).to eq(:native)
      expect(stats[:fallback]).to be(false)
      expect(stats).to include(
        records: 2, input_bytes: 0, output_bytes: expected.bytesize,
        stopped: false
      )
      expect(stats[:metrics]).to include(
        records: 2, output_bytes: expected.bytesize,
      )
      expect(stats[:metrics][:emit_nanos]).to be_a(Integer)
      expect(stats[:metrics][:serialize_nanos]).to be_a(Integer)

      pipe_sink = StringIO.new
      pipe_stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::XmlDirectory, :xml,
        NativeStreamSpec::XML_INPUT, pipe_sink
      )
      expect(pipe_sink.string).to eq(expected)
      expect(pipe_stats[:lane]).to eq(:native)
      expect(pipe_stats[:fallback]).to be(false)
      expect(pipe_stats).to include(
        records: 2,
        input_bytes: NativeStreamSpec::XML_INPUT.bytesize,
        output_bytes: expected.bytesize,
        stopped: false,
      )
      expect(pipe_stats[:metrics][:reader]).to include(records_hydrated: 2)
      expect(pipe_stats[:metrics][:writer]).to include(records: 2)
    end

    it "reads XML records and events across readpartial chunk boundaries" do
      chunked = NativeStreamSpec::ChunkedReader.new(
        NativeStreamSpec::XML_INPUT, 1
      )
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlDirectory, :xml, chunked
      )
      expect(stats[:lane]).to eq(:native)
      expect(records.map(&:name)).to eq(%w[one two])
      expect(stats[:input_bytes]).to eq(
        NativeStreamSpec::XML_INPUT.bytesize,
      )

      utf8 = "<records><record><name>café — 日本語 😀</name></record></records>"
      utf8_records, = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlDirectory, :xml,
        NativeStreamSpec::ChunkedReader.new(utf8, 1)
      )
      expect(utf8_records.map(&:name)).to eq(["café — 日本語 😀"])

      events = []
      event_stats = Lutaml::Native.stream_events(
        NativeStreamSpec::ChunkedReader.new(utf8, 1),
      ) { |event| events << event }
      text = events.select { |event| event[:type] == :text }
        .map { |event| event[:text] }.join
      expect(text).to eq("café — 日本語 😀")
      expect(event_stats[:input_bytes]).to eq(utf8.bytesize)
      expect(event_stats[:start_elements]).to eq(3)
    end

    it "raises StreamInputError for malformed XML" do
      broken = "<records><record><name>one</name></record>"
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, broken
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamInputError)
      expect do
        Lutaml::Native.stream_pipe(
          NativeStreamSpec::XmlDirectory, :xml, broken, StringIO.new
        )
      end.to raise_error(Lutaml::Native::StreamInputError)
      expect do
        Lutaml::Native.stream_events(broken) { |_event| nil }
      end.to raise_error(Lutaml::Native::StreamInputError)
      expect do
        Lutaml::Native.visit_xml_events(broken) { |_event| nil }
      end.to raise_error(Lutaml::Native::StreamInputError)
    end

    it "names stream.xml.unsupported-root-content and falls back" do
      unsigned = '<records version="1"><record><name>one</name></record>' \
                 "</records>"
      plan = Lutaml::Native.plan_for(
        NativeStreamSpec::XmlRecord, :xml, nil
      )
      expect(plan).to be_a(Lutaml::Native::PlanEntry)
      expect do
        Lutaml::Native.stream_read(
          plan.handle, unsigned, model: NativeStreamSpec::XmlRecord
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamRefusalError) do |error|
        expect(error.clause).to eq("stream.xml.unsupported-root-content")
      end

      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::XmlDirectory, :xml, unsigned
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:refusal_clause]).to eq(
        "stream.xml.unsupported-root-content",
      )
      expect(records.map(&:name)).to eq(["one"])

      by_record = []
      rec_stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::XmlRecord, :xml, unsigned
      ) { |record| by_record << record }
      expect(rec_stats[:lane]).to eq(:ruby)
      expect(by_record.map(&:name)).to eq(["one"])
    end

    it "enforces XML bounds and cancellation" do
      seen = []
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          max_records: 1
        ) { |record| seen << record.name }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
      expect(seen).to eq(["one"])

      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          max_record_bytes: 4
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_record_bytes")
      end

      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          max_total_bytes: 4
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_total_bytes")
      end

      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          max_duration_ms: 0
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_duration")
      end

      token = Lutaml::Native::CancelToken.new
      token.cancel
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          cancel: token
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamCancelledError)

      token2 = Lutaml::Native::CancelToken.new
      cancelled = []
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT,
          cancel: token2
        ) do |record|
          cancelled << record.name
          token2.cancel
        end
      end.to raise_error(Lutaml::Native::StreamCancelledError)
      expect(cancelled).to eq(["one"])
    end

    it "streams XML events with batch parity and backpressure" do
      rich = '<records version="1" xmlns="urn:test"><record id="1">' \
             "<title>a &amp; b</title><![CDATA[x<y]]><!-- c -->" \
             "<?pi data?></record></records>"
      events = []
      stats = Lutaml::Native.stream_events(rich) { |event| events << event }

      expect(events.first).to eq(type: :start_document)
      expect(events.last).to eq(type: :end_document)
      start = events.find do |event|
        event[:type] == :start_element && event[:name] == "records"
      end
      expect(start[:attributes]).to eq("version" => "1")
      expect(start[:namespaces]).to eq([{ prefix: nil, uri: "urn:test" }])
      record = events.find do |event|
        event[:type] == :start_element && event[:name] == "record"
      end
      expect(record[:attributes]).to eq("id" => "1")
      expect(events).to include(type: :text, text: "a & b")
      expect(events).to include(type: :cdata, text: "x<y")
      expect(events).to include(type: :comment, text: " c ")
      expect(events).to include(
        type: :processing_instruction, target: "pi", data: "data",
      )
      expect(stats).to include(
        events: events.length, start_elements: 3, end_elements: 3,
        text_events: 1, cdata_events: 1, comment_events: 1,
        processing_instruction_events: 1, input_bytes: rich.bytesize,
        max_depth: 3, stopped: false
      )
      expect(stats[:peak_event_bytes]).to be_positive

      plain = '<records version="1"><record id="1">' \
              "<title>a &amp; b</title></record></records>"
      streamed = []
      Lutaml::Native.stream_events(plain) { |event| streamed << event }
      expect(normalize_streamed_events(streamed))
        .to eq(batch_xml_events(plain))
    end

    it "applies event backpressure, bounds and cancellation" do
      rich = '<records version="1" xmlns="urn:test"><record id="1">' \
             "<title>a &amp; b</title><![CDATA[x<y]]><!-- c -->" \
             "<?pi data?></record></records>"
      seen = []
      stop_stats = Lutaml::Native.stream_events(rich) do |event|
        seen << event
        :stop if event[:type] == :start_element && event[:name] == "record"
      end
      expect(stop_stats[:stopped]).to be(true)
      expect(stop_stats[:events]).to eq(seen.length)
      expect(seen.last[:type]).to eq(:start_element)
      expect(seen.last[:name]).to eq("record")

      too_many = []
      expect do
        Lutaml::Native.stream_events(rich, max_records: 2) do |event|
          too_many << event
        end
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
      expect(too_many.length).to eq(2)

      expect do
        Lutaml::Native.stream_events(rich, max_record_bytes: 3) { |_e| nil }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_record_bytes")
      end

      event_token = Lutaml::Native::CancelToken.new
      event_token.cancel
      expect do
        Lutaml::Native.stream_events(rich, cancel: event_token) { |_e| nil }
      end.to raise_error(Lutaml::Native::StreamCancelledError)
    end

    it "visits events through the push visitor with the same results" do
      plain = '<records><record id="1"><title>a &amp; b</title></record>' \
              '<record id="2"><title>two</title></record></records>'
      left = []
      left_stats = Lutaml::Native.stream_events(plain) { |e| left << e }
      right = []
      right_stats = Lutaml::Native.visit_xml_events(plain) { |e| right << e }
      expect(right).to eq(left)
      expect(right_stats).to eq(left_stats)

      seen = []
      stop_stats = Lutaml::Native.visit_xml_events(plain) do |event|
        seen << event
        :stop if event[:type] == :start_element && event[:name] == "title"
      end
      expect(stop_stats[:stopped]).to be(true)
      expect(stop_stats[:events]).to eq(seen.length)

      expect do
        Lutaml::Native.visit_xml_events(plain) { |_event| raise IOError, "block boom" }
      end.to raise_error(IOError, "block boom")
    end

    it "falls back to the Ruby XML lane when the native lane is disabled" do
      Lutaml::Model::Config.native_kv_lane = :ruby
      records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlDirectory, :xml, NativeStreamSpec::XML_INPUT
      )
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:fallback_reason]).to include("native_kv_lane")
      expect(records.map(&:name)).to eq(%w[one two])

      by_record, rec_stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::XmlRecord, :xml, NativeStreamSpec::XML_INPUT
      )
      expect(rec_stats[:lane]).to eq(:ruby)
      expect(by_record.map(&:name)).to eq(%w[one two])

      expected = batch_xml_output(%w[one two])
      sink = StringIO.new
      emit_stats = Lutaml::Native.stream_emit(
        NativeStreamSpec::XmlDirectory, :xml, records, sink
      )
      expect(emit_stats[:lane]).to eq(:ruby)
      expect(emit_stats[:fallback]).to be(true)
      expect(sink.string).to eq(expected)

      pipe_sink = StringIO.new
      pipe_stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::XmlDirectory, :xml,
        NativeStreamSpec::XML_INPUT, pipe_sink
      )
      expect(pipe_stats[:lane]).to eq(:ruby)
      expect(pipe_stats[:fallback]).to be(true)
      expect(pipe_sink.string).to eq(expected)
    end

    it "streams a large XML file within bounds without retaining records" do
      records_count = 5_000
      max_record_bytes = 256
      Tempfile.create(["lutaml-stream-large", ".xml"]) do |source|
        Tempfile.create(["lutaml-stream-large-out", ".xml"]) do |target|
          source.binmode
          target.binmode
          source.write("<records>")
          records_count.times do |index|
            source.write("<record><name>item #{index}</name></record>")
          end
          source.write("</records>")
          source.flush
          input_bytes = source.size
          source.rewind

          GC.start
          live_before = GC.stat(:heap_live_slots)
          stats = Lutaml::Native.stream_pipe(
            NativeStreamSpec::XmlDirectory, :xml, source, target,
            max_record_bytes: max_record_bytes,
            max_records: records_count,
            max_total_bytes: input_bytes
          )
          GC.start
          live_after = GC.stat(:heap_live_slots)

          expect(stats[:lane]).to eq(:native)
          expect(stats[:fallback]).to be(false)
          expect(stats[:records]).to eq(records_count)
          expect(stats[:input_bytes]).to eq(input_bytes)
          expect(stats[:peak_record_bytes]).to be <= max_record_bytes
          expect(stats[:stopped]).to be(false)
          expect(live_after - live_before).to be < 20_000

          target.flush
          target.rewind
          output = target.read
          expect(output.lines.length).to eq(records_count)
          expect(output.lines.first.strip)
            .to eq("<record><name>item 0</name></record>")
          expect(output.lines.last.strip)
            .to eq("<record><name>item #{records_count - 1}</name></record>")
          expect(stats[:output_bytes]).to eq(output.bytesize)
        end
      end
    end

    it "produces a passing XML parity and memory report" do
      report = Lutaml::Native::StreamReport.run(
        format: :xml, records: 300, record_bytes: 128,
        memory_cap_bytes: 8 * 1024 * 1024
      )
      expect(report[:format]).to eq(:xml)
      expect(report[:lane]).to eq(:native)
      expect(report[:fallback]).to be(false)
      expect(report[:parity]).to be(true)
      expect(report[:memory_cap_ok]).to be(true)
      expect(report[:passed]).to be(true)
      expect(report[:stats][:metrics][:reader]).to include(records_hydrated: 300)
      expect(Lutaml::Native::StreamReport.format_table(report))
        .to include("passed: true")
      expect(report[:capabilities].map { |c| c[:format] }).to include(:xml)
    end

    it "profiles an XML file through the event stream and CLI" do
      Tempfile.create(["lutaml-stream-events", ".xml"]) do |file|
        file.write("<records>#{'<record><name>x</name></record>' * 200}</records>")
        file.flush
        report = Lutaml::Native::StreamReport.run(
          xml_file: file.path, memory_cap_bytes: 8 * 1024 * 1024,
          rss_cap_bytes: 512 * 1024 * 1024
        )
        expect(report[:mode]).to eq("xml-file-events")
        expect(report[:passed]).to be(true)
        expect(report[:rss_cap_ok]).to be(true)
        expect(report[:event_stats]).to include(
          start_elements: 401, end_elements: 401, stopped: false,
        )
        expect(report[:event_stats][:chunks]).to be >= 1
        expect(Lutaml::Native::StreamReport.format_table(report))
          .to include("passed: true")
      end

      require "lutaml/cli"
      expect do
        Lutaml::CLI.start(
          ["stream-report", "--format", "xml", "--records", "100",
           "--record-bytes", "64", "--output", "json"],
        )
      end.to output(/"format":"xml".*"passed":true/).to_stdout
      Tempfile.create(["lutaml-stream-cli-events", ".xml"]) do |file|
        file.write("<records><record><name>x</name></record></records>")
        file.flush
        expect do
          Lutaml::CLI.start(
            ["stream-report", "--xml-file", file.path, "--output", "json",
             "--rss-cap-bytes", "536870912"],
          )
        end.to output(/"mode":"xml-file-events".*"passed":true/).to_stdout
      end
    end
  end

  describe "ineligible streams fall back with named refusal clauses" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "falls back for a single-document format with stream.full-tree-required" do
      input = '{"name":"plain"}'
      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::Plain, :json, input
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:refusal_clause]).to eq("stream.full-tree-required")
      expect(records.map(&:name)).to eq(["plain"])
    end

    it "falls back for an ineligible plan with a named reason" do
      input = %({"name":"a"}\n{"name":"b"})
      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::CustomNewDirectory, :jsonl, input
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:refusal_clause]).to be_nil
      expect(stats[:fallback_reason]).to include("custom self.new")
      expect(records.map(&:name)).to eq(%w[a b])
      expect(records).to all(be_a(NativeStreamSpec::CustomNew))
    end

    it "falls back for options that only the Ruby lane interprets" do
      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT,
        some_option: true
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:fallback_reason]).to include("options require the Ruby lane")
      expect(records.length).to eq(2)
    end

    it "raises FallbackError in strict mode naming the clause" do
      Lutaml::Model::Config.native_strict = true
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::Plain, :json, '{"name":"x"}'
        ) { |_record| nil }
      end.to raise_error(
        Lutaml::Native::FallbackError, /stream\.full-tree-required/
      )
    end

    it "honours the ruby lane preference even in strict mode" do
      Lutaml::Model::Config.native_kv_lane = :ruby
      Lutaml::Model::Config.native_strict = true
      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::Directory, :jsonl,
        NativeStreamSpec::JSONL_INPUT
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:fallback_reason]).to include("native_kv_lane")
      expect(records.length).to eq(2)
    end
  end

  describe "large documents and bounded state" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "streams a large file to a file within bounds without retaining records" do
      records_count = 5_000
      max_record_bytes = 160
      Tempfile.create(["lutaml-stream-large", ".jsonl"]) do |source|
        Tempfile.create(["lutaml-stream-large-out", ".jsonl"]) do |target|
          source.binmode
          target.binmode
          lines = Array.new(records_count) do |index|
            JSON.generate(
              full_name: "Person #{index}",
              age: index % 90,
              address: { city: "City #{index % 50}" },
            )
          end
          source.write(lines.join("\n"))
          source.flush
          input_bytes = source.size
          source.rewind

          GC.start
          live_before = GC.stat(:heap_live_slots)
          stats = Lutaml::Native.stream_pipe(
            NativeStreamSpec::Directory, :jsonl, source, target,
            max_record_bytes: max_record_bytes,
            max_records: records_count,
            max_total_bytes: input_bytes
          )
          GC.start
          live_after = GC.stat(:heap_live_slots)

          expect(stats[:lane]).to eq(:native)
          expect(stats[:fallback]).to be(false)
          expect(stats[:records]).to eq(records_count)
          expect(stats[:input_bytes]).to eq(input_bytes)
          expect(stats[:output_bytes]).to eq(input_bytes)
          expect(stats[:peak_record_bytes]).to be <= max_record_bytes
          expect(stats[:stopped]).to be(false)
          expect(live_after - live_before).to be < 20_000

          source.rewind
          expected = ruby_lane_output(
            NativeStreamSpec::Directory, :jsonl, source.read
          )
          target.flush
          target.rewind
          expect(target.read).to eq(expected)
          expect(stats[:output_bytes]).to eq(expected.bytesize)
        end
      end
    end
  end

  describe "threads and Ractors" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "streams correctly from concurrent Ruby threads" do
      results = Array.new(4) do |worker|
        Thread.new do
          input = Array.new(50) do |index|
            JSON.generate(full_name: "W#{worker}-#{index}", age: index)
          end.join("\n")
          records, stats = Lutaml::Native.stream_hydrate_all(
            NativeStreamSpec::Directory, :jsonl, input
          )
          [stats[:lane], stats[:records], records.map(&:name)]
        end
      end.map(&:value)

      results.each_with_index do |(lane, count, names), worker|
        expect(lane).to eq(:native)
        expect(count).to eq(50)
        expect(names.first).to eq("W#{worker}-0")
        expect(names.last).to eq("W#{worker}-49")
      end
    end

    it "falls back to the Ruby lane inside a worker Ractor" do
      skip_without_ractor_workers

      result = if defined?(Ractor::Port)
                 port = Ractor::Port.new
                 Ractor.new(
                   port, NativeStreamSpec::Directory,
                   NativeStreamSpec::JSONL_INPUT
                 ) do |out, klass, input|
                   stats = Lutaml::Native.stream_hydrate(
                     klass, :jsonl, input
                   ) { |record| record }
                   out << [
                     stats[:lane], stats[:fallback], stats[:records],
                     stats[:fallback_reason].to_s.include?("main Ractor")
                   ]
                 end
                 port.receive
               else
                 ractor = Ractor.new(
                   NativeStreamSpec::Directory,
                   NativeStreamSpec::JSONL_INPUT,
                 ) do |klass, input|
                   stats = Lutaml::Native.stream_hydrate(
                     klass, :jsonl, input
                   ) { |record| record }
                   [
                     stats[:lane], stats[:fallback], stats[:records],
                     stats[:fallback_reason].to_s.include?("main Ractor")
                   ]
                 end
                 if ractor.respond_to?(:value)
                   ractor.value
                 else
                   ractor.take
                 end
               end
      expect(result).to eq([:ruby, true, 2, true])
    end

    it "gives the same bytes as the Ruby lane on the JSONL corpus" do
      input = File.read(fixture_path("streaming/corpus.jsonl"))
      expected = ruby_lane_output(
        NativeStreamSpec::Directory, :jsonl, input
      )
      sink = StringIO.new
      stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::Directory, :jsonl, input, sink
      )
      expect(stats[:lane]).to eq(:native)
      expect(Digest::SHA256.hexdigest(sink.string))
        .to eq(Digest::SHA256.hexdigest(expected))
    end

    it "gives the same bytes as the Ruby lane on the YAMLS corpus" do
      input = File.read(fixture_path("streaming/corpus.yamls"))
      expected = ruby_lane_output(
        NativeStreamSpec::Directory, :yamls, input
      )
      sink = StringIO.new
      stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::Directory, :yamls, input, sink
      )
      expect(stats[:lane]).to eq(:native)
      expect(Digest::SHA256.hexdigest(sink.string))
        .to eq(Digest::SHA256.hexdigest(expected))
    end
  end

  describe "cancellation, bounds and reporting" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "stops a high-level stream when the token is cancelled" do
      token = Lutaml::Native::CancelToken.new
      seen = []
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::Directory, :jsonl,
          NativeStreamSpec::JSONL_INPUT, cancel: token
        ) do |record|
          seen << record.name
          token.cancel
        end
      end.to raise_error(Lutaml::Native::StreamCancelledError)
      expect(seen).to eq(["John"])
    end

    it "raises structured bounds errors from the high-level seam" do
      expect do
        Lutaml::Native.stream_hydrate(
          NativeStreamSpec::Directory, :jsonl,
          NativeStreamSpec::JSONL_INPUT, max_records: 1
        ) { |_record| nil }
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
    end

    it "raises FallbackError from collection hooks in strict mode" do
      Lutaml::Model::Config.native_strict = true
      expect do
        NativeStreamSpec::CustomNewDirectory.from_jsonl(%({"name":"a"}\n))
      end.to raise_error(Lutaml::Native::FallbackError, /custom self\.new/)
    end

    it "produces a passing parity and memory report" do
      report = Lutaml::Native::StreamReport.run(
        records: 300, record_bytes: 128,
        memory_cap_bytes: 8 * 1024 * 1024
      )
      expect(report[:lane]).to eq(:native)
      expect(report[:fallback]).to be(false)
      expect(report[:parity]).to be(true)
      expect(report[:memory_cap_ok]).to be(true)
      expect(report[:passed]).to be(true)
      expect(report[:capabilities]).not_to be_empty
      expect(report[:refusal_clauses].map { |c| c[:id] })
        .to include("stream.full-tree-required", "stream.lane-unavailable")
      expect(Lutaml::Native::StreamReport.format_table(report))
        .to include("passed: true")
    end

    it "prints the report from the lutaml CLI" do
      require "lutaml/cli"
      expect do
        Lutaml::CLI.start(
          ["stream-report", "--records", "100", "--record-bytes", "64",
           "--output", "json"],
        )
      end.to output(/"passed":true/).to_stdout
    end
  end

  describe "polymorphic streams" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "keeps polymorphic emission on the Ruby lane with case-plan types" do
      directory = NativeStreamSpec::PolyDirectory.new(
        [
          NativeStreamSpec::PolyZoo.new(
            animal: NativeStreamSpec::PolyDog.new(
              kind: "dog", name: "d", weight: 2.5,
            ),
          ),
        ],
      )
      ruby_output = begin
        Lutaml::Model::Config.native_kv_lane = :ruby
        directory.to_jsonl
      ensure
        Lutaml::Model::Config.native_kv_lane = :auto
      end
      output = directory.to_jsonl
      expect(output).to eq(ruby_output)
      expect(output).to include('"weight":2.5')
      expect(output).not_to include('"weight":"2.5"')

      sink = StringIO.new
      emit_stats = Lutaml::Native.stream_emit(
        NativeStreamSpec::PolyDirectory, :jsonl, directory.collection, sink
      )
      expect(emit_stats[:lane]).to eq(:ruby)
      expect(emit_stats[:fallback]).to be(true)
      expect(emit_stats[:fallback_reason]).to include("polymorphic")
      expect(sink.string).to eq(output)

      pipe_sink = StringIO.new
      pipe_stats = Lutaml::Native.stream_pipe(
        NativeStreamSpec::PolyDirectory, :jsonl, output, pipe_sink
      )
      expect(pipe_stats[:lane]).to eq(:ruby)
      expect(pipe_stats[:fallback]).to be(true)
      expect(pipe_sink.string).to eq(output)
    end

    it "raises FallbackError for polymorphic emission in strict mode" do
      directory = NativeStreamSpec::PolyDirectory.new(
        [
          NativeStreamSpec::PolyZoo.new(
            animal: NativeStreamSpec::PolyDog.new(
              kind: "dog", name: "d", weight: 2.5,
            ),
          ),
        ],
      )
      Lutaml::Model::Config.native_strict = true
      expect { directory.to_jsonl }.to raise_error(
        Lutaml::Native::FallbackError, /polymorphic/
      )
    end

    it "resolves class-level polymorphic children on the Ruby fallback lane" do
      input = '{"pet":{"_class":"NativeStreamSpec::PolyClassDog",' \
              '"name":"d","weight":2.5}}'
      ruby_records = ruby_lane_records(
        NativeStreamSpec::PolyClassDirectory, :jsonl, input
      )
      native_records, stats = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::PolyClassDirectory, :jsonl, input
      )
      expect(stats[:lane]).to eq(:native)
      expect(ruby_records.first.pet).to be_a(NativeStreamSpec::PolyClassDog)
      expect(native_records.first.pet).to be_a(
        NativeStreamSpec::PolyClassDog,
      )
      expect(native_records.first.pet.weight).to eq(2.5)
      expect(ruby_records.first.pet.weight).to eq(2.5)
    end

    it "reports a specific polymorphic reason for stream-format plans" do
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::UnsupportedPolymorphic, :jsonl, "{}"
      ) { |_record| nil }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback_reason]).to include("unsupported polymorphic form")
    end
  end

  describe "bounds and skipped records in collection hooks" do
    before do
      skip "lutaml_rs streaming extension is not available" unless native_streaming?
    end

    it "raises StreamBoundsError from collection hooks in auto and strict modes" do
      expect do
        NativeStreamSpec::Directory.from_jsonl(
          NativeStreamSpec::JSONL_INPUT, max_records: 1
        )
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end

      Lutaml::Model::Config.native_strict = true
      expect do
        NativeStreamSpec::Directory.from_jsonl(
          NativeStreamSpec::JSONL_INPUT, max_records: 1
        )
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
    end

    it "raises StreamBoundsError from collection emission bounds" do
      records, = Lutaml::Native.stream_hydrate_all(
        NativeStreamSpec::Directory, :jsonl, NativeStreamSpec::JSONL_INPUT
      )
      directory = NativeStreamSpec::Directory.new(records)
      expect do
        directory.to_jsonl(max_records: 1)
      end.to raise_error(Lutaml::Native::StreamBoundsError) do |error|
        expect(error.rule).to eq("stream.max_records")
      end
    end

    it "raises FallbackError for skipped records in strict mode" do
      input = "not json\n#{NativeStreamSpec::JSONL_INPUT}\n"
      Lutaml::Model::Config.native_strict = true
      expect do
        NativeStreamSpec::Directory.from_jsonl(input)
      end.to raise_error(Lutaml::Native::FallbackError, /skipped records/)
    end
  end
end
