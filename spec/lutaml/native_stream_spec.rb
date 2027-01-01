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
        :stream, :stream_jsonl, :stream_yamls
      )
      expect(Lutaml::Native.stream_available?(:jsonl)).to be(true)
      expect(Lutaml::Native.stream_available?(:yamls)).to be(true)
      expect(Lutaml::Native.stream_available?(:json)).to be(false)
      expect(Lutaml::Native.stream_available?(:xml)).to be(false)
      expect(Lutaml::Native.stream_capability_for(:json)[:refused_clause])
        .to eq("stream.full-tree-required")
      expect(Lutaml::Native.stream_capability_for(:xml)[:refused_clause])
        .to eq("stream.lane-unavailable")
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

    it "falls back for XML with stream.lane-unavailable" do
      xml = "<record><name>x</name></record>"
      records = []
      stats = Lutaml::Native.stream_hydrate(
        NativeStreamSpec::XmlRecord, :xml, xml
      ) { |record| records << record }
      expect(stats[:lane]).to eq(:ruby)
      expect(stats[:fallback]).to be(true)
      expect(stats[:refusal_clause]).to eq("stream.lane-unavailable")
      expect(records.map(&:name)).to eq(["x"])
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
