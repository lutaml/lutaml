#!/usr/bin/env ruby
# frozen_string_literal: true

# Native engine stress loop for lutaml/lutaml#2071.
#
# The engine faults tracked in lutaml#2071 are intermittent, GC- and
# allocator-dependent crashes: a SIGSEGV in Yeptris::JSON.load
# (leptris/yeptris-ruby#544) and glibc heap corruption from the leptris
# XML serializer (leptris/leptris-ruby#840). This script exercises both
# native lanes under GC pressure:
#
# * JSON: direct Yeptris::JSON.load, model from_json, model to_json
#   roundtrip, and a bounded tiny-document load under GC.stress;
# * XML: direct Leptris::XML.parse, pretty/compact document and element
#   serialization, model hydration on the plan lane and the interpretive
#   AdapterElement lane, and model emission (compact and pretty);
# * every operation runs with retained allocation churn and periodic
#   full GC / compaction so native node frees run under sweep pressure;
# * payload sizes vary across iterations so serializer buffer capacities
#   sweep past boundary conditions instead of repeating one length.
#
# Every result is validated so silent corruption fails the run. A native
# crash aborts the process with a signal status; both fail the job.
#
# Run from the repository root:
#   bundle exec rake stress:engines
#   bundle exec ruby -Ilib scripts/ci/engine_stress.rb
#
# Environment variables:
#   STRESS_MODE       json | xml | all (default: all)
#   STRESS_REPEATS    outer repeats (default: 3)
#   STRESS_ITERATIONS iterations per repeat (default: 4)
#   STRESS_RECORDS    base records per generated payload (default: 24)
#   STRESS_CHURN      retained allocation objects per iteration (default: 1500)
#   STRESS_GC_STRESS  "1"/"0": tiny GC.stress JSON load per repeat (default: 1)
#   STRESS_COMPACT    "1"/"0": GC.compact once per repeat (default: 1)

require "json"

begin
  require "lutaml/model"
rescue LoadError => e
  abort "engine-stress: lutaml/model is not loadable: #{e.message}"
end

module EngineStress
  LABEL = "engine-stress"
  VALID_MODES = %w[json xml all].freeze
  BIG_INTEGER = 9_007_199_254_740_993

  module Models
    class JsonMeta < Lutaml::Model::Serializable
      attribute :region, :string
      attribute :label, :string

      key_value do
        map "region", to: :region
        map "label", to: :label
      end
    end

    class JsonRecord < Lutaml::Model::Serializable
      attribute :id, :integer
      attribute :name, :string
      attribute :active, :boolean
      attribute :big, :integer
      attribute :tags, :string, collection: true
      attribute :meta, JsonMeta

      key_value do
        map "id", to: :id
        map "name", to: :name
        map "active", to: :active
        map "big", to: :big
        map "tags", to: :tags
        map "meta", to: :meta
      end
    end

    class JsonRoot < Lutaml::Model::Serializable
      attribute :version, :integer
      attribute :records, JsonRecord, collection: true

      key_value do
        map "version", to: :version
        map "records", to: :records
      end
    end

    class StressNamespace < Lutaml::Xml::Namespace
      uri "urn:example:lutaml:engine-stress"
      prefix_default "st"
      element_form_default :qualified
    end

    class XmlEntry < Lutaml::Model::Serializable
      attribute :id, :integer
      attribute :name, :string
      attribute :active, :boolean
      attribute :tags, :string, collection: true
      attribute :note, :string

      xml do
        element "entry"
        namespace StressNamespace
        map_attribute "id", to: :id
        map_attribute "active", to: :active
        map_element "name", to: :name
        map_element "tag", to: :tags
        map_element "note", to: :note
      end
    end

    class XmlRoot < Lutaml::Model::Serializable
      attribute :version, :integer
      attribute :entries, XmlEntry, collection: true

      xml do
        element "root"
        namespace StressNamespace
        map_attribute "version", to: :version
        map_element "entry", to: :entries
      end
    end
  end

  TINY_JSON = '{"a":1,"b":[1,2,3],"c":"x"}'
  TINY_JSON_EXPECTED = { "a" => 1, "b" => [1, 2, 3], "c" => "x" }.freeze
  TINY_XML = '<st:root xmlns:st="urn:example:lutaml:engine-stress" ' \
             'version="1"><st:entry id="1" active="true">' \
             "<st:name>A</st:name><st:tag>t</st:tag>" \
             "<st:note>n</st:note></st:entry></st:root>"

  module_function

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def env_int(name, default)
    raw = ENV.fetch(name, nil)
    return default if raw.nil? || raw.strip.empty?

    Integer(raw, 10)
  rescue ArgumentError
    abort "#{LABEL}: #{name} must be an integer (got #{raw.inspect})"
  end

  def env_flag(name, default)
    raw = ENV.fetch(name, nil)
    return default if raw.nil? || raw.strip.empty?

    !%w[0 false no off].include?(raw.strip.downcase)
  end

  def options
    repeats = env_int("STRESS_REPEATS", 3)
    iterations = env_int("STRESS_ITERATIONS", 4)
    records = env_int("STRESS_RECORDS", 24)
    churn = env_int("STRESS_CHURN", 1500)
    unless repeats.positive? && iterations.positive? && records.positive? &&
        churn.positive?
      abort "#{LABEL}: repeats, iterations, records and churn must all be " \
            "positive integers"
    end

    {
      repeats: repeats,
      iterations: iterations,
      records: records,
      churn: churn,
      gc_stress: env_flag("STRESS_GC_STRESS", true),
      compact: env_flag("STRESS_COMPACT", true),
    }
  end

  def mode
    value = ENV.fetch("STRESS_MODE", "all").strip.downcase
    unless VALID_MODES.include?(value)
      abort "#{LABEL}: STRESS_MODE must be one of #{VALID_MODES.join(', ')} " \
            "(got #{value.inspect})"
    end
    value
  end

  def prepare_adapters!(modes)
    if modes.include?("json")
      require "yeptris"
      Lutaml::Model::Config.json_adapter_type = :yeptris
      adapter = Lutaml::Model::Config.adapter_for(:json)
      unless adapter == Lutaml::Json::Adapter::YeptrisAdapter
        abort "#{LABEL}: JSON adapter resolved to #{adapter}, expected " \
              "Lutaml::Json::Adapter::YeptrisAdapter"
      end
    end

    return unless modes.include?("xml")

    require "leptris"
    Moxml::Adapter.load(:leptris)
    Lutaml::Model::Config.xml_adapter_type = :leptris
    adapter = Lutaml::Model::Config.adapter_for(:xml)
    unless adapter.engine_name == :leptris
      abort "#{LABEL}: XML adapter resolved to #{adapter.engine_name.inspect}, " \
            "expected :leptris"
    end
    return if Lutaml::Xml::Leptris.plan_path_compatible?

    abort "#{LABEL}: leptris #{Leptris::VERSION} is below the plan-path " \
          "floor #{Lutaml::Xml::Leptris::MIN_LEPTRIS_VERSION}"
  rescue LoadError => e
    abort "#{LABEL}: native engine is not loadable: #{e.message}"
  end

  def banner(modes, opts)
    json_version = defined?(::Yeptris) ? ::Yeptris::VERSION : "not loaded"
    xml_version = defined?(::Leptris) ? ::Leptris::VERSION : "not loaded"
    puts "#{LABEL}: ruby=#{RUBY_VERSION} platform=#{RUBY_PLATFORM} " \
         "modes=#{modes.join(',')} repeats=#{opts[:repeats]} " \
         "iterations=#{opts[:iterations]} records=#{opts[:records]} " \
         "churn=#{opts[:churn]} gc_stress=#{opts[:gc_stress]} " \
         "compact=#{opts[:compact]}"
    puts "#{LABEL}: lutaml=#{Lutaml::Model::VERSION} " \
         "yeptris=#{json_version} leptris=#{xml_version} " \
         "moxml=#{Moxml::VERSION}"
  end

  def force_gc
    GC.start(full_mark: true, immediate_sweep: true)
  end

  # Retained garbage keeps the heap populated while the native call runs,
  # so its Ruby allocations trigger collections instead of always seeing a
  # freshly swept heap.
  def allocate_churn(count, seed)
    Array.new(count) { |index| "stress-churn-#{seed}-#{index}-" * 3 }
  end

  def json_payload(record_count)
    records = Array.new(record_count) do |index|
      {
        "id" => index,
        "name" => "Record #{index} \u2603 <&> \"quoted\"",
        "active" => index.even?,
        "big" => BIG_INTEGER + index,
        "tags" => ["alpha", "beta", "tag-#{index}"],
        "meta" => {
          "region" => "R#{index % 5}",
          "label" => "n\u00e9 #{index}",
        },
      }
    end
    { "version" => 1, "records" => records }
  end

  def xml_payload(entry_count)
    lines = [
      %(<?xml version="1.0" encoding="UTF-8"?>),
      %(<st:root xmlns:st="urn:example:lutaml:engine-stress" version="1">),
    ]
    entry_count.times do |index|
      active = index.even? ? "true" : "false"
      lines << %(  <st:entry id="#{index}" active="#{active}">)
      lines << %(    <st:name>Entry #{index} &amp; &lt;friends&gt; \u2603</st:name>)
      lines << %(    <st:tag>alpha</st:tag>)
      lines << %(    <st:tag>tag-#{index}</st:tag>)
      lines << %(    <st:note>note #{index}</st:note>)
      lines << %(  </st:entry>)
    end
    lines << %(</st:root>)
    "#{lines.join("\n")}\n"
  end

  def validate_json_hash!(parsed, expected, label)
    raise "#{label}: not a Hash (#{parsed.class})" unless parsed.is_a?(Hash)
    raise "#{label}: parsed value differs from JSON.parse" unless parsed == expected

    records = parsed["records"]
    count = expected["records"].length
    raise "#{label}: record count #{records.length} != #{count}" unless records.length == count

    last = records.last
    unless last["id"] == count - 1 &&
        last["big"] == BIG_INTEGER + count - 1 &&
        last["tags"] == ["alpha", "beta", "tag-#{count - 1}"] &&
        last["meta"]["region"] == "R#{(count - 1) % 5}"
      raise "#{label}: last record content mismatch"
    end
  end

  def validate_json_model!(model, record_count, label)
    raise "#{label}: version mismatch" unless model.version == 1
    unless model.records.length == record_count
      raise "#{label}: model record count #{model.records.length} != #{record_count}"
    end

    first = model.records.first
    last = model.records.last
    unless first.id.zero? && first.big == BIG_INTEGER &&
        first.name.include?("Record 0 \u2603") &&
        first.tags == ["alpha", "beta", "tag-0"] &&
        first.meta.region == "R0"
      raise "#{label}: first record content mismatch"
    end
    unless last.id == record_count - 1 &&
        last.active == (record_count - 1).even? &&
        last.name.include?("Record #{record_count - 1}") &&
        last.meta.label == "n\u00e9 #{record_count - 1}"
      raise "#{label}: last record content mismatch"
    end
  end

  def validate_xml_model!(model, entry_count, label)
    raise "#{label}: version mismatch" unless model.version == 1
    unless model.entries.length == entry_count
      raise "#{label}: entry count #{model.entries.length} != #{entry_count}"
    end

    first = model.entries.first
    last = model.entries.last
    unless first.id.zero? && first.active == true &&
        first.name.include?("Entry 0 & <friends> \u2603") &&
        first.tags == ["alpha", "tag-0"] && first.note == "note 0"
      raise "#{label}: first entry content mismatch"
    end
    unless last.id == entry_count - 1 &&
        last.active == (entry_count - 1).even? &&
        last.name.include?("Entry #{entry_count - 1}") &&
        last.tags == ["alpha", "tag-#{entry_count - 1}"] &&
        last.note == "note #{entry_count - 1}"
      raise "#{label}: last entry content mismatch"
    end
  end

  def validate_serialized_xml!(text, entry_count, label)
    raise "#{label}: serialized XML is empty" unless text.is_a?(String) && !text.empty?

    last = entry_count - 1
    unless text.include?("Entry #{last}") &&
        text.include?("note #{last}") &&
        text.rstrip.end_with?("</st:root>")
      raise "#{label}: serialized XML content mismatch (bytes=#{text.bytesize})"
    end
  end

  def validate_direct_xml!(document, entry_count, label)
    raise "#{label}: document is nil" unless document

    root = document.root
    raise "#{label}: root element is nil" unless root

    name = root.name.to_s
    raise "#{label}: root name #{name.inspect} mismatch" unless name.end_with?("root")

    entries = root.children.select do |child|
      child.is_a?(::Leptris::XML::Element) &&
        child.name.to_s.end_with?("entry")
    end
    unless entries.length == entry_count
      raise "#{label}: raw parse entry count #{entries.length} != #{entry_count}"
    end
  end

  def validate_tiny_serialized_xml!(text, label)
    unless text.is_a?(String) && text.include?("<st:root") &&
        text.include?(">A<") && text.rstrip.end_with?("</st:root>")
      raise "#{label}: tiny serialized XML content mismatch"
    end
  end

  def tiny_xml_roundtrip(repeat)
    tiny = ::Leptris::XML.parse(TINY_XML)
    validate_tiny_serialized_xml!(tiny.to_xml(indent: 2),
                                  "xml repeat=#{repeat + 1} tiny pretty")
  end

  def gc_stress_json_check
    previous = GC.stress
    GC.stress = true
    parsed = ::Yeptris::JSON.load(TINY_JSON)
    raise "GC.stress JSON load mismatch" unless parsed == TINY_JSON_EXPECTED
  ensure
    GC.stress = previous
  end

  def run_json_stress(opts)
    json = ::JSON.generate(json_payload(opts[:records]))
    expected = ::JSON.parse(json)
    started = monotonic
    operations = 0

    opts[:repeats].times do |repeat|
      puts "#{LABEL}: json repeat #{repeat + 1}/#{opts[:repeats]} start"
      retained = []
      force_gc

      opts[:iterations].times do |iteration|
        iteration_label = "json repeat=#{repeat + 1} iteration=#{iteration + 1}"
        churn = allocate_churn(opts[:churn], iteration)

        parsed = ::Yeptris::JSON.load(json)
        validate_json_hash!(parsed, expected, "#{iteration_label} direct load")

        model = Models::JsonRoot.from_json(json)
        validate_json_model!(model, opts[:records], "#{iteration_label} from_json")

        dumped = ::Yeptris::JSON.load(model.to_json)
        validate_json_hash!(dumped, expected, "#{iteration_label} dump/load")

        retained << (iteration.even? ? parsed : model)
        retained.shift if retained.size > 4
        churn.clear
        operations += 1
        force_gc
      end

      retained.clear
      force_gc
      gc_stress_json_check if opts[:gc_stress]
      force_gc
      GC.compact if opts[:compact]
      puts "#{LABEL}: json repeat #{repeat + 1}/#{opts[:repeats]} ok"
    end

    elapsed = monotonic - started
    puts format("%<label>s: json PASS repeats=%<repeats>d iterations=%<iterations>d " \
                "records=%<records>d operations=%<operations>d elapsed=%<elapsed>.2fs",
                label: LABEL, repeats: opts[:repeats], iterations: opts[:iterations],
                records: opts[:records], operations: operations, elapsed: elapsed)
  end

  def run_xml_stress(opts)
    previous_fast = Lutaml::Model::Config.instance.xml_plan_fast_path
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      Models::XmlRoot, Lutaml::Model::Config.default_register
    )
    raise "#{LABEL}: XML model has no compiled plan" unless plan

    started = monotonic
    operations = 0

    opts[:repeats].times do |repeat|
      puts "#{LABEL}: xml repeat #{repeat + 1}/#{opts[:repeats]} start"
      retained = []
      force_gc

      opts[:iterations].times do |iteration|
        iteration_label = "xml repeat=#{repeat + 1} iteration=#{iteration + 1}"
        linear_iteration = (repeat * opts[:iterations]) + iteration
        count = opts[:records] + (linear_iteration % 32)
        xml = xml_payload(count)
        churn = allocate_churn(opts[:churn], iteration)

        document = ::Leptris::XML.parse(xml)
        validate_direct_xml!(document, count, "#{iteration_label} raw parse")
        validate_serialized_xml!(document.to_xml(indent: 0), count,
                                 "#{iteration_label} document compact")
        validate_serialized_xml!(document.to_xml(indent: 2), count,
                                 "#{iteration_label} document pretty")
        validate_serialized_xml!(document.root.to_xml(indent: 2), count,
                                 "#{iteration_label} element pretty")

        Lutaml::Model::Config.instance.xml_plan_fast_path = true
        planned = Models::XmlRoot.from_xml(xml)
        validate_xml_model!(planned, count, "#{iteration_label} plan hydrate")
        validate_serialized_xml!(planned.to_xml, count,
                                 "#{iteration_label} plan compact emit")
        validate_serialized_xml!(planned.to_xml(pretty: true), count,
                                 "#{iteration_label} plan pretty emit")

        Lutaml::Model::Config.instance.xml_plan_fast_path = false
        interpretive = Models::XmlRoot.from_xml(xml)
        validate_xml_model!(interpretive, count,
                            "#{iteration_label} interpretive hydrate")
        validate_serialized_xml!(interpretive.to_xml, count,
                                 "#{iteration_label} interpretive emit")

        retained << document if iteration.even?
        retained << planned if iteration.odd?
        retained.shift if retained.size > 4
        churn.clear
        operations += 1
        force_gc
      end

      Lutaml::Model::Config.instance.xml_plan_fast_path = true
      retained.clear
      force_gc
      tiny_xml_roundtrip(repeat)
      force_gc
      GC.compact if opts[:compact]
      puts "#{LABEL}: xml repeat #{repeat + 1}/#{opts[:repeats]} ok"
    end

    elapsed = monotonic - started
    puts format("%<label>s: xml PASS repeats=%<repeats>d iterations=%<iterations>d " \
                "records=%<records>d operations=%<operations>d elapsed=%<elapsed>.2fs",
                label: LABEL, repeats: opts[:repeats], iterations: opts[:iterations],
                records: opts[:records], operations: operations, elapsed: elapsed)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast
  end

  def main
    $stdout.sync = true
    selected_mode = mode
    modes = selected_mode == "all" ? %w[json xml] : [selected_mode]
    opts = options
    prepare_adapters!(modes)
    banner(modes, opts)

    run_json_stress(opts) if modes.include?("json")
    run_xml_stress(opts) if modes.include?("xml")

    puts "#{LABEL}: PASS mode=#{selected_mode} " \
         "yeptris=#{defined?(::Yeptris) ? ::Yeptris::VERSION : 'not loaded'} " \
         "leptris=#{defined?(::Leptris) ? ::Leptris::VERSION : 'not loaded'}"
    0
  rescue StandardError => e
    warn "#{LABEL}: FAIL #{e.class}: #{e.message}"
    warn e.backtrace.first(10).join("\n") if e.backtrace
    1
  end
end

exit EngineStress.main if $PROGRAM_NAME == __FILE__
