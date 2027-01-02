#!/usr/bin/env ruby
# frozen_string_literal: true

# Lutaml/Moxml-layer profiler for the external ISO 10303 workloads.
#
# The MXG stack pins its own bundle (Lutaml 0.12.74, Moxml 0.6.97, Ceradoc
# 3.0.63, Metanorma 3.6.17 at the lock named in the report). Run this script
# under that bundle so the layers are measured at the versions under test:
#
#   RELATON_USE_API=0 \
#     BUNDLE_GEMFILE=/tmp/nextgraph-img-wt/Gemfile \
#     BUNDLE_DISABLE_LOCAL_REVISION_CHECK=true \
#     bundle exec ruby benchmark/competitive/iso10303_profile.rb \
#       --mode all --output-dir /tmp/iso10303-profile
#
# Modes:
#   artifacts  summarize built part41 artifacts and the MXG report/log
#   ceradoc    Ceradoc.parse_file on the preprocessed part41 document plus the
#              Lutaml YAML cache fixed-point sequence GraphCache performs
#   semantic   Metanorma::Document::Builder::Source.parse, document model
#              build, and root.to_xml on the preprocessed part41 document,
#              plus XML plan/PlanSerializer eligibility
#   moxml      raw Moxml (leptris and nokogiri) parse/emit of the semantic and
#              presentation XML artifacts
#   all        every mode whose artifacts are available

require "fileutils"
require "json"
require "optparse"
require "time"
require "tmpdir"

REPO_ROOT = File.expand_path("../..", __dir__)
$LOAD_PATH.unshift(File.join(REPO_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(REPO_ROOT, "lib"))

require_relative "lib/iso10303"
require_relative "lib/process_stats"
require_relative "lib/environment"

module Iso10303Profile
  DEFAULT_OUTPUT_DIR = "/tmp/iso10303-profile"

  module_function

  def snapshot
    GC.start
    {
      "cpu_s" => CompetitiveBench::ProcessStats.cpu_time,
      "wall_s" => CompetitiveBench::ProcessStats.wall_time,
      "allocs" => CompetitiveBench::ProcessStats.allocated_objects,
    }
  end

  def delta(before, after = snapshot)
    {
      "cpu_ms" => ((after["cpu_s"] - before["cpu_s"]) * 1000.0).round(3),
      "wall_ms" => ((after["wall_s"] - before["wall_s"]) * 1000.0).round(3),
      "allocs" => after["allocs"] - before["allocs"],
    }
  end

  def measure
    before = snapshot
    value = yield
    after = snapshot
    [delta(before, after), value]
  end

  def run(options)
    paths = CompetitiveBench::Iso10303.paths(root: options[:root])
    probe = CompetitiveBench::Iso10303.probe(paths)
    load_start = CompetitiveBench::ProcessStats.load_average
    modes = options[:mode] == "all" ? %w[artifacts ceradoc semantic moxml] : [options[:mode]]
    sections = {}
    modes.each do |mode|
      sections[mode] = case mode
                       when "artifacts" then artifacts_mode(paths, probe)
                       when "ceradoc" then ceradoc_mode(paths, probe)
                       when "semantic" then semantic_mode(paths, probe)
                       when "moxml" then moxml_mode(paths, probe)
                       else
                         raise ArgumentError, "unknown mode #{mode.inspect}"
                       end
    end
    load_end = CompetitiveBench::ProcessStats.load_average
    logical = CompetitiveBench::Environment.cpu_info["logical_count"]
    result = {
      "schema" => "lutaml-iso10303-profile-v1",
      "generated_at" => Time.now.utc.iso8601,
      "command" => ["bundle exec ruby benchmark/competitive/iso10303_profile.rb",
                    *options[:argv]].join(" "),
      "environment" => {
        "os" => CompetitiveBench::Environment.os_info,
        "cpu" => CompetitiveBench::Environment.cpu_info,
        "ruby" => CompetitiveBench::Environment.ruby_info,
        "gems" => CompetitiveBench::Environment.gem_versions,
        "git" => CompetitiveBench::Environment.git_info(10),
        "load_average" => { "start" => load_start, "end" => load_end },
        "load_status" => CompetitiveBench::ProcessStats.load_status(load_start, logical),
      },
      "probe" => probe,
      "sections" => sections,
    }
    write_outputs(result, options)
    puts "ISO 10303 profile (#{modes.join(', ')}) -> " \
         "#{File.join(options[:output_dir], "#{options[:name]}.md")}"
    first = result["environment"]["load_status"]["status"]
    puts "host load status: #{first}"
    0
  end

  def require_artifacts!(probe)
    return if probe.dig("part41", "status") == "available"

    raise "ISO 10303 part41 artifacts unavailable: #{probe.dig('part41', 'reason')}"
  end

  def artifacts_mode(paths, probe)
    entries = CompetitiveBench::Iso10303.measure(all_paths: paths)
    {
      "probe" => probe,
      "external_workloads" => entries,
    }
  end

  def ceradoc_mode(paths, probe)
    require_artifacts!(probe)
    require "ceradoc"
    path = paths["part41_preprocessed"]
    phase_rows = {}
    before = snapshot
    doc = Ceradoc.parse_file(path)
    parsed = delta(before)
    phase_rows["ceradoc_parse_file"] = parsed.merge(
      "class" => doc.class.name,
      "input_bytes" => File.size(path),
    )
    yaml = nil
    phase_rows["lutaml_to_yaml_1"], yaml = measure { doc.to_yaml }
    phase_rows["lutaml_to_yaml_1"]["yaml_bytes"] = yaml.bytesize
    restored = nil
    phase_rows["lutaml_from_yaml_1"], restored = measure { doc.class.from_yaml(yaml) }
    phase_rows["lutaml_from_yaml_1"]["class"] = restored.class.name
    canonical = nil
    phase_rows["lutaml_to_yaml_2"], canonical = measure { restored.to_yaml }
    phase_rows["lutaml_to_yaml_2"]["yaml_bytes"] = canonical.bytesize
    check = nil
    phase_rows["lutaml_from_yaml_2"], check = measure { doc.class.from_yaml(canonical) }
    final = nil
    phase_rows["lutaml_to_yaml_3"], final = measure { check.to_yaml }
    phase_rows["lutaml_to_yaml_3"]["fixed_point"] = (final == canonical)
    lutaml_rows = phase_rows.select { |name, _| name.start_with?("lutaml_") }
    lutaml_cpu = lutaml_rows.values.sum { |row| row["cpu_ms"] }
    lutaml_allocs = lutaml_rows.values.sum { |row| row["allocs"] }
    total = phase_rows.values
    total_cpu = total.sum { |row| row["cpu_ms"] }
    total_allocs = total.sum { |row| row["allocs"] }
    {
      "input" => { "path" => path, "bytes" => File.size(path), "lines" => File.foreach(path).count },
      "phases" => phase_rows,
      "lutaml_cache_sequence" => {
        "description" => "GraphCache#encode_lutaml performs 3 to_yaml and 2 from_yaml calls " \
                         "to verify a fixed point; this sequence reproduces that work.",
        "cpu_ms" => lutaml_cpu.round(3),
        "allocs" => lutaml_allocs,
        "cpu_share_of_parse_plus_roundtrip" => (lutaml_cpu / total_cpu).round(4),
        "allocation_share_of_parse_plus_roundtrip" => (lutaml_allocs.to_f / total_allocs).round(4),
        "yaml_bytes" => yaml.bytesize,
      },
      "total_cpu_ms" => total_cpu.round(3),
      "total_allocs" => total_allocs,
    }
  rescue StandardError => e
    { "status" => "failed", "error" => "#{e.class}: #{e.message}" }
  end

  def semantic_mode(paths, probe)
    require_artifacts!(probe)
    require "metanorma"
    require "metanorma-iso"
    file = paths["part41_preprocessed"]
    base_dir = File.dirname(file)
    processor = Metanorma::Registry.instance.find_processor(:iso)
    backend = processor.converter_backend
    phases = {}
    source = File.read(file, encoding: "utf-8").gsub("\r\n", "\n")
    t0 = snapshot
    core = nil
    phases["model_source_parse"], core = measure do
      Metanorma::Document::Builder::Source.parse(
        source, base_dir: base_dir, resolve_includes: true, docfile: file,
      )
    end
    phases["model_source_parse"]["class"] = core.class.name
    node = nil
    phases["attributes"], node = measure do
      Metanorma::Document::Builder::Attributes.from_document(
        core, filename: file, backend: backend,
              output_dir: File.join(Dir.tmpdir, "iso10303-profile-out"),
              novalid: true, log: nil, extra_attributes: {},
      )
    end
    converter = nil
    phases["flavor_converter"], converter = measure do
      Metanorma::Document::Builder::FlavorConverter.for(backend, node)
    end
    root = nil
    phases["document_builder"], root = measure do
      Metanorma::Document::Builder.build(
        core, root_class: Metanorma::Document::Builder.root_class_for(backend),
              converter: converter, node: node,
      )
    end
    phases["document_builder"]["root_class"] = root.class.name
    xml = nil
    phases["root_to_xml"], xml = measure do
      root.to_xml(declaration: true, encoding: "UTF-8",
                  escape_entities: true, indent: 0)
    end
    phases["root_to_xml"]["xml_bytes"] = xml.bytesize
    phases["root_to_xml"]["xml_lines"] = xml.count("\n") + 1
    plan = nil
    begin
      require "lutaml/xml/leptris"
      register = Lutaml::Model::Config.default_register
      t1 = snapshot
      plan = Lutaml::Xml::Leptris::PlanCompiler.compile(root.class, register)
      phases["plan_compile"] = delta(t1).merge(
        "plan" => !plan.nil?,
        "plan_stats" => Lutaml::Xml::Leptris::PlanCompiler.plan_stats,
        "serializable" => plan ? Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan) : nil,
      )
    rescue StandardError => e
      phases["plan_compile"] = { "error" => "#{e.class}: #{e.message}" }
    end
    total = snapshot
    {
      "input" => { "path" => file, "bytes" => File.size(file) },
      "backend" => backend.to_s,
      "phases" => phases,
      "total" => delta(t0, total),
      "plan_blockers" => plan_blockers(phases["plan_compile"]),
    }
  rescue StandardError => e
    { "status" => "failed", "error" => "#{e.class}: #{e.message}" }
  end

  def plan_blockers(plan_phase)
    return [] unless plan_phase.is_a?(Hash)
    return ["plan_compile failed: #{plan_phase['error']}"] if plan_phase["error"]

    blockers = []
    blockers << "PlanSerializer.serializable? is false" if plan_phase["serializable"] == false
    blockers << "PlanCompiler returned nil" if plan_phase["plan"] == false
    stats = plan_phase["plan_stats"] || {}
    stats.each do |clause, count|
      next if count.to_i.zero?

      blockers << "plan opt-out #{clause}=#{count}"
    end
    blockers
  end

  def moxml_mode(paths, probe)
    require_artifacts!(probe)
    require "moxml"
    files = {
      "semantic_xml" => paths["part41_semantic_xml"],
      "presentation_xml" => paths["part41_presentation_xml"],
    }
    result = {}
    files.each do |label, path|
      next unless File.exist?(path)

      text = File.read(path, encoding: "UTF-8")
      phases = {}
      %i[leptris nokogiri].each do |engine|
        ctx = Moxml.new(engine)
        doc = nil
        phases["#{engine}_parse"], doc = measure { ctx.parse(text) }
        out = nil
        phases["#{engine}_to_xml"], out = measure { doc.to_xml }
        phases["#{engine}_to_xml"]["output_bytes"] = out.bytesize
      end
      result[label] = {
        "path" => path,
        "bytes" => text.bytesize,
        "phases" => phases,
      }
    end
    result
  rescue StandardError => e
    { "status" => "failed", "error" => "#{e.class}: #{e.message}" }
  end

  def write_outputs(result, options)
    FileUtils.mkdir_p(options[:output_dir])
    base = File.join(options[:output_dir], options[:name])
    File.write("#{base}.json", "#{JSON.pretty_generate(result)}\n")
    File.write("#{base}.md", render_markdown(result))
  end

  def render_markdown(result)
    env = result["environment"]
    lines = ["# ISO 10303 / MXG Lutaml-layer profile", ""]
    lines << "Generated: #{result['generated_at']}"
    lines << "Command: `#{result['command']}`"
    lines << "Ruby: #{env.dig('ruby', 'version')} (#{env.dig('ruby', 'platform')}); " \
             "LutaML: #{env.dig('gems', 'lutaml')}; Moxml: #{env.dig('gems', 'moxml')}; " \
             "Nokogiri: #{env.dig('gems', 'nokogiri')}"
    lines << "Load average: #{Array(env.dig('load_average', 'start')).join(' ')} at start; " \
             "#{Array(env.dig('load_average', 'end')).join(' ')} at end"
    lines << "Host load status: **#{env.dig('load_status', 'status')}** " \
             "(#{env.dig('load_status', 'load_per_cpu')} per logical CPU)"
    lines << ""
    result["sections"].each do |mode, section|
      lines << "## #{mode}"
      lines << ""
      lines.concat(render_section(mode, section))
      lines << ""
    end
    lines.join("\n")
  end

  def render_section(mode, section)
    return ["Status: #{section['status']} — #{section['error']}"] if section["status"] == "failed"

    case mode
    when "artifacts"
      lines = ["(See `latest.md` ISO 10303 external workloads for the table.)", ""]
      Array(section["external_workloads"]).each do |entry|
        lines << "- `#{entry['id']}`: #{entry['status']} " \
                 "wall=#{entry.dig('metrics', 'wall_s')}s " \
                 "peak_rss_gb=#{entry.dig('metrics', 'peak_rss_gb')} " \
                 "#{entry['reason']}"
      end
      lines
    when "ceradoc"
      lines = ["Input: `#{section.dig('input', 'path')}` (#{section.dig('input', 'bytes')} bytes, " \
               "#{section.dig('input', 'lines')} lines)", "",
               "| Phase | CPU ms | Wall ms | Allocs | Notes |",
               "| --- | --- | --- | --- | --- |"]
      section["phases"].each do |name, row|
        notes = row.reject { |k, _| %w[cpu_ms wall_ms allocs].include?(k) }
                   .map { |k, v| "#{k}=#{v}" }.join(", ")
        lines << "| #{name} | #{num(row['cpu_ms'])} | #{num(row['wall_ms'])} | " \
                 "#{row['allocs']} | #{notes} |"
      end
      seq = section["lutaml_cache_sequence"]
      lines << ""
      lines << "Lutaml YAML cache sequence (3 emits + 2 parses): #{num(seq['cpu_ms'])} ms CPU, " \
               "#{seq['allocs']} allocations, #{seq['yaml_bytes']} YAML bytes; " \
               "CPU share #{seq['cpu_share_of_parse_plus_roundtrip']}, " \
               "allocation share #{seq['allocation_share_of_parse_plus_roundtrip']}."
      lines
    when "semantic"
      lines = ["Input: `#{section.dig('input', 'path')}` (#{section.dig('input', 'bytes')} bytes)", "",
               "| Phase | CPU ms | Wall ms | Allocs | Notes |",
               "| --- | --- | --- | --- | --- |"]
      section["phases"].each do |name, row|
        notes = row.reject { |k, _| %w[cpu_ms wall_ms allocs].include?(k) }
                   .map { |k, v| "#{k}=#{compact(v)}" }.join(", ")
        lines << "| #{name} | #{num(row['cpu_ms'])} | #{num(row['wall_ms'])} | " \
                 "#{row['allocs']} | #{notes} |"
      end
      lines << ""
      lines << "Total: #{num(section.dig('total', 'cpu_ms'))} ms CPU, " \
               "#{section.dig('total', 'allocs')} allocations."
      lines << ""
      lines << "Plan blockers: #{section['plan_blockers'].empty? ? 'none' : section['plan_blockers'].join('; ')}"
      lines
    when "moxml"
      lines = ["| File | Bytes | Phase | CPU ms | Wall ms | Allocs | Notes |",
               "| --- | --- | --- | --- | --- | --- | --- |"]
      section.each do |label, file|
        file["phases"].each do |phase, row|
          lines << "| #{label} | #{file['bytes']} | #{phase} | #{num(row['cpu_ms'])} | " \
                   "#{num(row['wall_ms'])} | #{row['allocs']} | " \
                   "#{row['output_bytes'] ? "output_bytes=#{row['output_bytes']}" : ''} |"
        end
      end
      lines
    else
      ["(no renderer)"]
    end
  end

  def num(value)
    value.nil? ? "-" : format("%.3f", value.to_f)
  end

  def compact(value)
    text = value.is_a?(String) ? value : JSON.generate(value)
    text.length > 120 ? "#{text[0, 117]}..." : text
  end
end

if $PROGRAM_NAME == __FILE__
  options = {
    root: nil,
    mode: "artifacts",
    output_dir: Iso10303Profile::DEFAULT_OUTPUT_DIR,
    name: "iso10303-profile",
    argv: ARGV.dup,
  }
  OptionParser.new do |parser|
    parser.banner = "Usage: ruby benchmark/competitive/iso10303_profile.rb [options]"
    parser.on("--root DIR", "ISO 10303 SRL data tree root") { |v| options[:root] = v }
    parser.on("--mode MODE", "artifacts|ceradoc|semantic|moxml|all (default artifacts)") do |v|
      options[:mode] = v
    end
    parser.on("--output-dir DIR", "Output directory") { |v| options[:output_dir] = v }
    parser.on("--name NAME", "Output basename") { |v| options[:name] = v }
    parser.on("-h", "--help", "Show this help") do
      puts parser
      exit 0
    end
  end.parse!
  exit Iso10303Profile.run(options)
end
