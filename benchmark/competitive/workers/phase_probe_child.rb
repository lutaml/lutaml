#!/usr/bin/env ruby
# frozen_string_literal: true

# Child process for the phase profiler: a fresh Ruby process that loads
# the requested libraries, optionally a model file, runs the first-use and
# warm operations for one workload, and writes a JSON result. The parent
# measures process wall time and classifies host load.

require "fileutils"
require "json"

module PhaseProbeChild
  ENTRY_CPU = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  ENTRY_WALL = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  ENTRY_FEATURES = $LOADED_FEATURES.dup
  ENTRY_ALLOCATED = GC.stat(:total_allocated_objects)

  module_function

  def cpu_time
    Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  end

  def wall_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def round3(value)
    value.to_f.round(3)
  end

  def measure
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    heap_before = GC.stat(:heap_live_slots)
    cpu0 = cpu_time
    wall0 = wall_time
    value = yield
    cpu1 = cpu_time
    wall1 = wall_time
    allocs = GC.stat(:total_allocated_objects) - before
    heap_delta = GC.stat(:heap_live_slots) - heap_before
    GC.enable
    row = {
      "cpu_ms" => round3((cpu1 - cpu0) * 1000.0),
      "wall_ms" => round3((wall1 - wall0) * 1000.0),
      "allocs" => allocs,
      "heap_live_slots_delta" => heap_delta,
    }
    [row, value]
  ensure
    GC.enable
  end

  def native_info
    {
      "loaded" => Lutaml::Native.extension_loaded?,
      "version" => Lutaml::Native.extension_version,
      "kv_plan" => Lutaml::Native.plan_path_compatible?,
      "xml_plan" => Lutaml::Native.xml_plan_compatible?,
    }
  rescue StandardError => e
    { "error" => "#{e.class}: #{e.message}" }
  end

  def write_result(path, value)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#{JSON.pretty_generate(value)}\n")
  end

  def gem_name_for(feature)
    match = feature.match(%r{/gems/[^/]+/gems/([^/]+)/})
    return nil unless match

    match[1].sub(/-\d.*\z/, "")
  end

  def load_requires(requires)
    features_before = $LOADED_FEATURES.dup
    alloc_before = GC.stat(:total_allocated_objects)
    cpu0 = cpu_time
    wall0 = wall_time
    requires.each { |path| require path }
    added = $LOADED_FEATURES - features_before
    gem_files = Hash.new(0)
    added.each do |feature|
      name = gem_name_for(feature)
      gem_files[name] += 1 if name
    end
    {
      "cpu_ms" => round3((cpu_time - cpu0) * 1000.0),
      "wall_ms" => round3((wall_time - wall0) * 1000.0),
      "features" => added.length,
      "lutaml_files" => added.count { |feature| feature.include?("/lib/lutaml/") },
      "gem_files" => gem_files.sort_by { |_, count| -count }.to_h,
      "allocs" => GC.stat(:total_allocated_objects) - alloc_before,
    }
  end

  def resolve_model(job)
    case job.fetch("model_family")
    when "kv"
      require_relative "../models/kv_models"
      CompetitiveBench::KvModels::MODEL_CLASSES.fetch(job.fetch("model_key"))
    when "xml"
      require_relative "../models/xml_models"
      CompetitiveBench::XmlModels::MODELS.fetch(job.fetch("model_key"))
    when "rdf"
      require_relative "../models/rdf_models"
      CompetitiveBench::RdfModels::MODEL_CLASSES.fetch(job.fetch("model_key"))
    else
      raise ArgumentError, "unknown model family #{job['model_family'].inspect}"
    end
  end

  def configure(job)
    if (adapter = job["adapter"]) && !adapter.empty?
      Lutaml::Model::Config.xml_adapter_type = adapter.to_sym
    end
    return unless (lane = job["lane"]) && !lane.empty?

    Lutaml::Model::Config.native_kv_lane = lane == "native_auto" ? :auto : lane.to_sym
  end

  def normalize_object_facts(object)
    require_relative "../lib/format_fixtures"
    hash = object.to_hash
    hash = JSON.parse(JSON.generate(hash))
    CompetitiveBench::FormatFixtures.repository_facts(
      CompetitiveBench::FormatFixtures.normalize_repository_data(hash),
    )
  rescue StandardError
    {}
  end

  def lml_facts(object)
    return {} unless object

    authors = object.authors || []
    identifiers = object.identifiers || []
    {
      "id" => object.id,
      "title" => object.title,
      "status" => object.status.to_s,
      "issued" => object.issued.to_s,
      "price" => object.price.nil? ? nil : object.price.to_s,
      "peer_reviewed" => object.peer_reviewed,
      "author_count" => authors.length,
      "first_author_name" => authors.first&.name,
      "first_author_orcid" => authors.first&.orcid,
      "identifier_count" => identifiers.length,
      "first_identifier_scheme" => identifiers.first&.scheme,
      "first_identifier_value" => identifiers.first&.value,
    }
  end

  def run_kv(job, model, text)
    require_relative "../lib/format_fixtures"
    format = job.fetch("format")
    source = format == "hash" ? CompetitiveBench::FormatFixtures.repository_data(job.fetch("scale")) : text
    parse_call = -> { model.public_send(:"from_#{format}", source) }
    first_parse_row, object = measure(&parse_call)
    emit_call = -> { model.public_send(:"to_#{format}", object) }
    first_emit_row, output = measure(&emit_call)
    warm_parse_row, = measure(&parse_call)
    warm_emit_row, = measure(&emit_call)
    facts = normalize_object_facts(object)
    output_bytes = output.is_a?(String) ? output.bytesize : nil
    {
      "timings" => {
        "first_parse" => first_parse_row,
        "first_emit" => first_emit_row,
        "warm_parse" => warm_parse_row,
        "warm_emit" => warm_emit_row,
      },
      "facts" => facts,
      "facts_match" => facts == job["expected_facts"],
      "output_bytes" => output_bytes,
    }
  end

  def run_xml(job, model, text)
    first_parse_row, object = measure { model.from_xml(text) }
    first_emit_row, output = measure { object.to_xml }
    warm_parse_row, = measure { model.from_xml(text) }
    warm_emit_row, = measure { object.to_xml }
    facts = if job["facts_family"] == "repository"
              normalize_object_facts(object)
            else
              {}
            end
    {
      "timings" => {
        "first_parse" => first_parse_row,
        "first_emit" => first_emit_row,
        "warm_parse" => warm_parse_row,
        "warm_emit" => warm_emit_row,
      },
      "facts" => facts,
      "facts_match" => facts.empty? ? nil : facts == job["expected_facts"],
      "output_bytes" => output.bytesize,
    }
  end

  def run_lml(job)
    require "lutaml/lml"
    source = File.read(job.fetch("lml_path"), encoding: "UTF-8")
    valid_json = File.read(job.fetch("valid_path"), encoding: "UTF-8")
    first_compile_row, first_classes = measure do
      Lutaml::Lml.compile(source, namespace: Module.new)
    end
    klass = first_classes.fetch("Publication")
    first_parse_row, parsed = measure do
      object = klass.from_json(valid_json)
      [object, object.validate]
    end
    object, errors = parsed
    first_serialize_row, output = measure { object.to_json }
    warm_compile_row, = measure { Lutaml::Lml.compile(source, namespace: Module.new) }
    warm_parse_row, = measure do
      warm_object = klass.from_json(valid_json)
      [warm_object, warm_object.validate]
    end
    warm_serialize_row, = measure { object.to_json }
    facts = lml_facts(object)
    {
      "timings" => {
        "first_compile" => first_compile_row,
        "first_parse" => first_parse_row,
        "first_emit" => first_serialize_row,
        "warm_compile" => warm_compile_row,
        "warm_parse" => warm_parse_row,
        "warm_emit" => warm_serialize_row,
      },
      "facts" => facts,
      "facts_match" => facts == job["expected_facts"],
      "valid_errors" => Array(errors).map(&:message),
      "output_bytes" => output.bytesize,
    }
  end

  def run_turtle(job, model, text)
    require_relative "../lib/format_fixtures"
    first_parse_row, object = measure { model.from_turtle(text) }
    first_emit_row, output = measure { object.to_turtle }
    warm_parse_row, = measure { model.from_turtle(text) }
    warm_emit_row, = measure { object.to_turtle }
    facts = CompetitiveBench::FormatFixtures.concept_facts(object)
    {
      "timings" => {
        "first_parse" => first_parse_row,
        "first_emit" => first_emit_row,
        "warm_parse" => warm_parse_row,
        "warm_emit" => warm_emit_row,
      },
      "facts" => facts,
      "facts_match" => facts == job["expected_facts"],
      "output_bytes" => output.bytesize,
    }
  end

  def run_load(job)
    load = load_requires(job.fetch("requires"))
    {
      "mode" => "load",
      "requires" => job.fetch("requires"),
      "require_cpu_ms" => load["cpu_ms"],
      "require_wall_ms" => load["wall_ms"],
      "features" => load["features"],
      "lutaml_files" => load["lutaml_files"],
      "gem_files" => load["gem_files"],
      "require_allocs" => load["allocs"],
      "entry_cpu_ms" => round3(ENTRY_CPU * 1000.0),
      "entry_wall_ms" => round3(ENTRY_WALL * 1000.0),
      "preload_features" => ENTRY_FEATURES.length,
      "preload_allocs" => ENTRY_ALLOCATED,
      "total_cpu_ms" => round3(cpu_time * 1000.0),
      "peak_rss_kb" => peak_rss_kb,
    }
  end

  def peak_rss_kb
    require_relative "../lib/process_stats"
    CompetitiveBench::ProcessStats.peak_rss_kb
  rescue StandardError
    nil
  end

  def first_use_evidence(job, model, text)
    require_relative "../lib/phase_evidence"
    operation = case job.fetch("kind")
                when "kv"
                  require_relative "../lib/format_fixtures"
                  format = job.fetch("format")
                  source = if format == "hash"
                             CompetitiveBench::FormatFixtures.repository_data(job.fetch("scale"))
                           else
                             text
                           end
                  -> { model.public_send(:"from_#{format}", source) }
                when "xml"
                  -> { model.from_xml(text) }
                when "turtle"
                  -> { model.from_turtle(text) }
                end
    return { "status" => "skipped", "reason" => "no first-use evidence for #{job['kind']}" } unless operation

    { "status" => "ok",
      "allocation_sites" => CompetitiveBench::PhaseEvidence.allocation_sites(
        limit: 25, repo_root: job.fetch("repo_root")
      ) { operation.call } }
  end

  def run_workload(job)
    load = load_requires(job.fetch("requires"))
    model_cpu = 0.0
    model = nil
    if job["model_file"]
      cpu0 = cpu_time
      require File.expand_path(job.fetch("model_file"), job.fetch("repo_root"))
      model_cpu = round3((cpu_time - cpu0) * 1000.0)
      model = resolve_model(job)
    end
    configure(job)

    fixture_cpu0 = cpu_time
    text = nil
    if job["fixture_path"]
      text = File.read(job.fetch("fixture_path"), encoding: "UTF-8")
    end
    fixture_cpu = round3((cpu_time - fixture_cpu0) * 1000.0)

    if job["mode"] == "first_use_evidence"
      return {
        "mode" => "first_use_evidence",
        "kind" => job.fetch("kind"),
        "first_use_evidence" => first_use_evidence(job, model, text),
        "setup" => {
          "require_cpu_ms" => load["cpu_ms"],
          "require_features" => load["features"],
          "require_allocs" => load["allocs"],
          "model_load_cpu_ms" => model_cpu,
          "fixture_read_cpu_ms" => fixture_cpu,
        },
      }
    end

    body = case job.fetch("kind")
           when "kv" then run_kv(job, model, text)
           when "xml" then run_xml(job, model, text)
           when "lml" then run_lml(job)
           when "turtle" then run_turtle(job, model, text)
           else raise ArgumentError, "unknown child kind #{job['kind'].inspect}"
           end

    {
      "mode" => "workload",
      "kind" => job.fetch("kind"),
      "tool_version" => defined?(Lutaml::Model::VERSION) ? Lutaml::Model::VERSION : nil,
      "native" => native_info,
      "setup" => {
        "require_cpu_ms" => load["cpu_ms"],
        "require_wall_ms" => load["wall_ms"],
        "require_features" => load["features"],
        "require_allocs" => load["allocs"],
        "model_load_cpu_ms" => model_cpu,
        "fixture_read_cpu_ms" => fixture_cpu,
        "entry_cpu_ms" => round3(ENTRY_CPU * 1000.0),
        "entry_wall_ms" => round3(ENTRY_WALL * 1000.0),
      },
      "peak_rss_kb" => peak_rss_kb,
      "total_process_cpu_ms" => round3(cpu_time * 1000.0),
      "total_process_wall_ms" => round3((wall_time - ENTRY_WALL) * 1000.0),
    }.merge(body)
  end

  def main(argv)
    job = JSON.parse(File.read(argv.fetch(0), encoding: "UTF-8"))
    result = if job["mode"] == "load"
               run_load(job)
             else
               run_workload(job)
             end
    write_result(job.fetch("result_path"), result)
    0
  rescue StandardError => e
    if defined?(job) && job && job["result_path"]
      write_result(job.fetch("result_path"), {
                     "error" => "#{e.class}: #{e.message}",
                     "backtrace" => Array(e.backtrace).first(8),
                   })
    end
    warn "#{e.class}: #{e.message}\n#{Array(e.backtrace).first(8).join("\n")}"
    1
  end
end

exit PhaseProbeChild.main(ARGV.dup) if $PROGRAM_NAME == __FILE__
