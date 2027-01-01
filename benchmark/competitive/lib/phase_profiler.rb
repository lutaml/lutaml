# frozen_string_literal: true

# Phase-level performance profiler for LutaML workloads.
#
# Runs, per representative workload (XML, JSON, YAML, TOML, Hash, LML,
# RDF/Turtle; small/medium tiers by default and large tiers with --slow):
#
#   * end-to-end parse and emit operations;
#   * the component phases behind them (raw engine parse/emit, adapter
#     parse, complement scan, plan compile cold/warm, descriptor walk,
#     plan hydration, native fused/hydrate/emit entry points, model walk,
#     adapter serialization);
#   * fresh-process library load, model setup, and first-use vs warm
#     timings (child process);
#   * optional allocation-site and method-call evidence (untimed).
#
# All timings are CPU and wall time per operation from medians of
# repeated samples with GC disabled in the timed window; allocation
# counts are Ruby total_allocated_objects deltas in the same window.

require "json"
require "time"
require "tmpdir"
require "rbconfig"

require_relative "harness"
require_relative "environment"
require_relative "process_stats"
require_relative "format_fixtures"
require_relative "baselines"
require_relative "phase_evidence"
require_relative "phase_report"
require_relative "load_probes"

module CompetitiveBench
  module PhaseProfiler
    SCHEMA = "lutaml-phase-profile-v1"
    CHILD_WORKER = File.join(WORKERS_DIR, "phase_probe_child.rb")
    DEFAULT_OUTPUT_DIR = File.join(ROOT, "results")

    ALL_FAMILIES = %w[xml xml_clean json yaml toml hash lml rdf].freeze
    KV_FAMILIES = %w[json yaml toml hash].freeze
    SCALE_TIERS = FormatFixtures::SCALES.keys.freeze
    SLOW_TIERS = ["large"].freeze

    LOAD_TARGETS = LoadProbes::LOAD_TARGETS

    Phase = Struct.new(
      :name, :kind, :callable, :prepare, :config, :evidence, :facts, :notes,
      keyword_init: true
    )

    Workload = Struct.new(
      :id, :family, :tier, :lane, :slow, :fixture, :phases, :fresh,
      :verification, keyword_init: true
    )

    module_function

    def default_options
      {
        output_dir: DEFAULT_OUTPUT_DIR,
        samples: 3,
        warmup: 1,
        timeout: 180,
        only: nil,
        slow: false,
        evidence: false,
        evidence_large: false,
        fresh: true,
        load: true,
        load_samples: nil,
        quiet: false,
        output_name: "phase-profile",
        argv: [],
      }
    end

    def run(options = {})
      opts = default_options.merge(options)
      Dir.mktmpdir("lutaml-phase-profile-") do |scratch|
        load_start = ProcessStats.load_average
        env = collect_environment(load_start, opts)
        workloads = build_workloads(scratch, opts)
        results = workloads.map do |workload|
          run_workload(workload, opts, scratch)
        end
        loads = opts[:load] ? LoadProbes.run(
          samples: opts[:load_samples] || opts[:samples],
          timeout: opts[:timeout],
        ) : []
        load_end = ProcessStats.load_average
        logical = env.dig("cpu", "logical_count")
        status = ProcessStats.load_status(load_start, logical)
        env["load_average"] = { "start" => load_start, "end" => load_end }
        env["load_status"] = status.merge("logical_cpus" => logical)
        env["load_caveat"] = status["status"] == "loaded"

        result = {
          "schema" => SCHEMA,
          "generated_at" => Time.now.utc.iso8601,
          "command" => command_line(opts),
          "settings" => {
            "samples" => opts[:samples],
            "warmup" => opts[:warmup],
            "slow" => opts[:slow],
            "evidence" => opts[:evidence],
            "fresh" => opts[:fresh],
            "load" => opts[:load],
            "only" => opts[:only],
          },
          "environment" => env,
          "loads" => loads,
          "workloads" => results,
          "totals" => totals(results, loads),
        }
        write_outputs(result, opts)
        print_summary(result, opts) unless opts[:quiet]
        result.dig("totals", "errors").zero? ? 0 : 1
      end
    end

    def command_line(opts)
      ["bundle exec ruby benchmark/competitive/profile_phases.rb", *opts[:argv]].join(" ")
    end

    def totals(results, loads)
      workloads_with_errors = results.count do |workload|
        workload["error"] ||
          Array(workload["phases"]&.values).any? { |phase| phase["status"] == "failed" } ||
          (workload["fresh_process"] && workload["fresh_process"]["error"])
      end
      load_errors = Array(loads).count { |entry| entry["status"] == "failed" }
      {
        "workloads" => results.length,
        "load_targets" => Array(loads).length,
        "errors" => workloads_with_errors + load_errors,
      }
    end

    # ------------------------------------------------------------ environment

    def collect_environment(load_start, opts)
      require "lutaml/model"
      {
        "collected_at" => Time.now.utc.iso8601,
        "os" => Environment.os_info,
        "cpu" => Environment.cpu_info,
        "memory_bytes" => Environment.memory_bytes,
        "ruby" => Environment.ruby_info,
        "gems" => Environment.gem_versions,
        "git" => Environment.git_info(10),
        "library_version" => Environment.library_version,
        "native" => native_info,
        "load_average_start" => load_start,
        "settings" => {
          "samples" => opts[:samples],
          "warmup" => opts[:warmup],
          "slow" => opts[:slow],
          "evidence" => opts[:evidence],
        },
      }
    end

    def native_info
      require "lutaml/model"
      {
        "loaded" => Lutaml::Native.extension_loaded?,
        "version" => Lutaml::Native.extension_version,
        "kv_plan" => Lutaml::Native.plan_path_compatible?,
        "xml_plan" => Lutaml::Native.xml_plan_compatible?,
        "capabilities" => Lutaml::Native.native_capabilities.map(&:to_s),
        "load_error" => Lutaml::Native.extension_load_error&.message,
      }
    rescue StandardError => e
      { "loaded" => false, "error" => "#{e.class}: #{e.message}" }
    end

    # ---------------------------------------------------------- option helpers

    def selected_families(only)
      return ALL_FAMILIES.dup if only.nil? || only.empty? || only.include?("all")

      out = []
      only.each do |token|
        case token
        when "kv"
          out.concat(KV_FAMILIES)
        when "xml"
          out.concat(%w[xml xml_clean])
        when "turtle"
          out << "rdf"
        else
          out << token
        end
      end
      unknown = out - ALL_FAMILIES
      raise ArgumentError, "unknown family(s): #{unknown.join(', ')}" unless unknown.empty?

      out.uniq
    end

    def selected_scales(opts)
      opts[:slow] ? SCALE_TIERS : SCALE_TIERS - SLOW_TIERS
    end

    # ----------------------------------------------------------- build helpers

    def build_workloads(scratch, opts)
      require "lutaml/model"
      families = selected_families(opts[:only])
      scales = selected_scales(opts)
      manifest = JSONUtil.read(File.join(FIXTURES_DIR, "manifest.json"))

      needed_formats = []
      needed_formats.concat(KV_FAMILIES) if (families & KV_FAMILIES).any?
      needed_formats << "turtle" if families.include?("rdf")
      needed_formats << "xml" if families.include?("xml_clean")
      entries = if needed_formats.empty?
                  {}
                else
                  FormatFixtures.write(scratch, formats: needed_formats, scales: scales)
                end

      workloads = []
      workloads.concat(build_kv_workloads(entries, families, scales)) if (families & KV_FAMILIES).any?
      workloads.concat(build_xml_workloads(manifest, families, scales)) if families.include?("xml")
      workloads.concat(build_xml_clean_workloads(entries, families, scales)) if families.include?("xml_clean")
      workloads.concat(build_lml_workloads) if families.include?("lml")
      workloads.concat(build_rdf_workloads(entries, families, scales)) if families.include?("rdf")
      workloads
    end

    def with_config(config)
      return yield if config.nil? || config.empty?

      saved = config.keys.to_h { |key| [key, Lutaml::Model::Config.public_send(key)] }
      config.each { |key, value| Lutaml::Model::Config.public_send(:"#{key}=", value) }
      yield
    ensure
      if defined?(saved) && saved
        saved.each do |key, value|
          if value.nil? && key.to_s.end_with?("_adapter_type")
            format = key.to_s.delete_suffix("_adapter_type")
            Lutaml::Model::Config.public_send(:"unset_#{format}_adapter_type")
          else
            Lutaml::Model::Config.public_send(:"#{key}=", value)
          end
        end
      end
    end

    def native_lane_available?
      require "lutaml/model"
      Lutaml::Native.extension_loaded? && Lutaml::Native.plan_path_compatible?
    rescue StandardError
      false
    end

    # -------------------------------------------------------------- KV workloads

    def build_kv_workloads(entries, families, scales)
      require_relative "../models/kv_models"
      model = CompetitiveBench::KvModels::Repository
      register = Lutaml::Model::Config.default_register
      lanes = ["ruby"]
      lanes.unshift("native_auto") if native_lane_available?

      workloads = []
      (KV_FAMILIES & families).each do |format|
        scales.each do |scale|
          entry = entries.fetch("#{format}/#{scale}")
          source = format == "hash" ? entry["data"] : File.read(entry["path"])
          lanes.each do |lane|
            native = lane == "native_auto"
            lane_cfg = { native_kv_lane: native ? :auto : :ruby }
            prepared = with_config(lane_cfg) do
              object = model.public_send(:"from_#{format}", source)
              adapter = Lutaml::Model::Config.adapter_for(format.to_sym)
              parsed = if format == "hash"
                         source
                       else
                         adapter.parse(source, {})
                       end
              wire_hash = with_config(native_kv_lane: :ruby) do
                model.public_send(:"as_#{format}", object)
              end
              { object: object, adapter: adapter, parsed: parsed, wire_hash: wire_hash }
            end
            object = prepared[:object]
            adapter = prepared[:adapter]
            parsed = prepared[:parsed]
            wire_hash = prepared[:wire_hash]

            phases = []
            phases << Phase.new(
              name: "end_to_end_parse", kind: "end_to_end",
              callable: -> { model.public_send(:"from_#{format}", source) },
              config: lane_cfg, evidence: true,
              facts: ->(value) { { "class" => value.class.name } },
            )
            phases << Phase.new(
              name: "end_to_end_emit", kind: "end_to_end",
              callable: -> { model.public_send(:"to_#{format}", object) },
              config: lane_cfg, evidence: true,
              facts: ->(value) { { "bytes" => value.is_a?(String) ? value.bytesize : nil } },
            )

            if native
              if format == "json"
                phases << Phase.new(
                  name: "native_hydrate_source", kind: "native",
                  callable: lambda {
                    result = Lutaml::Native.hydrate_json_source(model, register, source, {})
                    result.equal?(Lutaml::Native::NOT_HANDLED) ? :not_handled : result
                  },
                  config: lane_cfg,
                  facts: ->(value) { { "handled" => value != :not_handled } },
                )
                phases << Phase.new(
                  name: "native_emit_source", kind: "native",
                  callable: lambda {
                    result = Lutaml::Native.emit_json_source(model, register, object, {})
                    result.equal?(Lutaml::Native::NOT_HANDLED) ? :not_handled : result
                  },
                  config: lane_cfg,
                  facts: ->(value) { { "handled" => value != :not_handled,
                                       "bytes" => value.is_a?(String) ? value.bytesize : nil } },
                )
              end
              phases << Phase.new(
                name: "native_plan_compile_cold", kind: "plan_compile",
                callable: lambda {
                  Lutaml::Native.clear_cached_plans!
                  Lutaml::Native.plan_for(model, format.to_sym, register)
                },
                config: lane_cfg,
                facts: lambda { |value|
                  if value.is_a?(Lutaml::Native::PlanFailure)
                    { "status" => "ineligible", "kind" => value.kind.to_s,
                      "reason" => value.reason.to_s[0, 160] }
                  else
                    { "status" => "plan", "fusible" => value.fusible,
                      "emit_fusible" => value.emit_fusible }
                  end
                },
              )
              unless format == "hash"
                phases << Phase.new(
                  name: "native_hydrate_parsed", kind: "native",
                  callable: -> { model.from_hash(parsed) },
                  config: lane_cfg,
                )
                phases << Phase.new(
                  name: "native_emit_hash", kind: "native",
                  callable: -> { model.public_send(:"as_#{format}", object) },
                  config: lane_cfg,
                )
              end
            end

            unless format == "hash"
              ruby_cfg = { native_kv_lane: :ruby }
              phases << Phase.new(
                name: "adapter_parse", kind: "component",
                callable: -> { adapter.parse(source, {}) },
                config: ruby_cfg,
                facts: ->(value) { { "class" => value.class.name } },
              )
              phases << Phase.new(
                name: "hydrate_from_parsed", kind: "component",
                callable: -> { model.from_hash(parsed) },
                config: ruby_cfg,
              )
              phases << Phase.new(
                name: "model_walk", kind: "component",
                callable: -> { model.public_send(:"as_#{format}", object) },
                config: ruby_cfg,
              )
              phases << Phase.new(
                name: "adapter_serialize", kind: "component",
                callable: lambda {
                  adapter.new(wire_hash, register: register)
                         .public_send(:"to_#{format}")
                },
                config: ruby_cfg,
                facts: ->(value) { { "bytes" => value.is_a?(String) ? value.bytesize : nil } },
              )
            end

            verification = verify_kv(model, format, source, entry)
            workloads << Workload.new(
              id: "kv/#{format}/#{scale}/#{lane}",
              family: format, tier: scale, lane: lane,
              slow: SLOW_TIERS.include?(scale),
              fixture: fixture_info(entry, format, scale),
              phases: phases,
              verification: verification,
              fresh: fresh_kv_spec(format, scale, lane, entry),
            )
          end
        end
      end
      workloads
    end

    def verify_kv(model, format, source, entry)
      output = nil
      object = with_config(native_kv_lane: :auto) do
        model.public_send(:"from_#{format}", source)
      end
      facts = object_facts(object)
      output = model.public_send(:"to_#{format}", object)
      output_text = output.is_a?(String) ? output : JSON.generate(output)
      reparse_input = format == "hash" ? output : output_text
      reparsed = model.public_send(:"from_#{format}", reparse_input)
      reparse_facts = object_facts(reparsed)
      {
        "expected_facts" => entry["expected_facts"],
        "parsed_facts_match" => facts == entry["expected_facts"],
        "roundtrip_facts_match" => reparse_facts == entry["expected_facts"],
        "output_bytes" => output.is_a?(String) ? output.bytesize : output_text.bytesize,
      }
    rescue StandardError => e
      { "error" => "#{e.class}: #{e.message}" }
    end

    def object_facts(object)
      hash = object.to_hash
      hash = JSON.parse(JSON.generate(hash))
      FormatFixtures.repository_facts(FormatFixtures.normalize_repository_data(hash))
    rescue StandardError
      {}
    end

    def fixture_info(entry, format, scale)
      {
        "id" => entry["id"],
        "format" => format,
        "scale" => scale,
        "path" => entry["path"] ? Files.relative_to_repo(entry["path"]) : nil,
        "bytes" => entry["bytes"],
        "sha256" => entry["sha256"],
      }
    end

    def fresh_kv_spec(format, scale, lane, entry)
      {
        "kind" => "kv",
        "model_file" => "benchmark/competitive/models/kv_models.rb",
        "model_family" => "kv",
        "model_key" => "repository",
        "format" => format,
        "scale" => scale,
        "lane" => lane,
        "fixture_path" => entry["path"],
        "requires" => ["lutaml/model"],
        "expected_facts" => entry["expected_facts"],
      }
    end

    # ------------------------------------------------------------- XML builders

    def build_xml_workloads(manifest, families, scales)
      return [] unless families.include?("xml")

      require_relative "../models/xml_models"
      manifest.fetch("xml").each_with_object([]) do |fixture, workloads|
        next unless fixture["model"]
        next unless CompetitiveBench::XmlModels::MODELS.key?(fixture["model"])

        tier = xml_tier(fixture["id"])
        next unless scales.include?(tier)

        path = File.join(FIXTURES_DIR, fixture.fetch("path"))
        text = File.read(path, encoding: "UTF-8")
        model_key = fixture["model"]
        %w[leptris nokogiri].each do |adapter|
          workloads << build_xml_workload(
            id: "xml/#{fixture['id']}/#{adapter}",
            family: "xml", tier: tier, adapter: adapter,
            model: CompetitiveBench::XmlModels::MODELS.fetch(model_key),
            model_family: "xml", model_key: model_key,
            text: text, source_path: path, fixture: {
              "id" => "xml/#{fixture['id']}",
              "format" => "xml",
              "scale" => tier,
              "path" => Files.relative_to_repo(path),
              "bytes" => text.bytesize,
              "sha256" => Files.sha256(path),
            },
            expected_facts: fixture["expected_facts"],
            facts_family: nil,
          )
        end
      end
    end

    def xml_tier(id)
      case id
      when "features" then "small"
      when "niso_sts" then "medium"
      else "large"
      end
    end

    def build_xml_clean_workloads(entries, families, scales)
      return [] unless families.include?("xml_clean")

      require_relative "../models/kv_models"
      model = CompetitiveBench::KvModels::Repository
      scales.each_with_object([]) do |scale, workloads|
        entry = entries.fetch("xml/#{scale}")
        path = entry.fetch("path")
        text = File.read(path, encoding: "UTF-8")
        workloads << build_xml_workload(
          id: "xml_clean/#{scale}/leptris",
          family: "xml_clean", tier: scale, adapter: "leptris",
          model: model, model_family: "kv", model_key: "repository",
          text: text, source_path: path,
          fixture: {
            "id" => "xml_clean/#{scale}",
            "format" => "xml",
            "scale" => scale,
            "path" => Files.relative_to_repo(path),
            "bytes" => text.bytesize,
            "sha256" => entry["sha256"],
          },
          expected_facts: entry["expected_facts"],
          facts_family: "repository",
        )
      end
    end

    def build_xml_workload(id:, family:, tier:, adapter:, model:, model_family:, model_key:,
                           text:, source_path:, fixture:, expected_facts:, facts_family:)
      register = Lutaml::Model::Config.default_register
      adapter_cfg = { xml_adapter_type: adapter.to_sym }
      native_available = native_lane_available?
      leptris = adapter == "leptris"

      state = {}
      with_config(adapter_cfg) do
        state[:adapter_class] = Lutaml::Model::Config.adapter_for(:xml)
        state[:object] = model.from_xml(text)
        state[:raw_doc] = Baselines.parse_xml_raw(adapter, text)
        state[:adapter_doc] = state[:adapter_class].parse(text, {})
        if leptris
          state[:plan] = Lutaml::Xml::Leptris::PlanCompiler.compile(model, register)
          state[:report] = Lutaml::Xml::Leptris::ComplementScanner.scan(
            state[:raw_doc], state[:plan]
          )
          state[:walked] = state[:plan][:descriptor].walk(state[:raw_doc].root)
        end
      end
      object = state[:object]
      plan = state[:plan]
      report = state[:report]
      adapter_class = state[:adapter_class]
      complement_merge = object.is_a?(Lutaml::Model::Complementable) &&
        object.complement&.merge_required?
      serializable = leptris && plan && Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)

      phases = []
      phases << Phase.new(
        name: "end_to_end_from_xml", kind: "end_to_end",
        callable: -> { model.from_xml(text) },
        config: adapter_cfg, evidence: true,
        facts: ->(value) { { "class" => value.class.name } },
      )
      phases << Phase.new(
        name: "end_to_end_to_xml", kind: "end_to_end",
        callable: -> { object.to_xml },
        config: adapter_cfg, evidence: true,
        facts: ->(value) { { "bytes" => value.is_a?(String) ? value.bytesize : nil } },
      )
      phases << Phase.new(
        name: "raw_parse", kind: "raw_baseline",
        callable: -> { Baselines.parse_xml_raw(adapter, text) },
        config: adapter_cfg,
        facts: lambda { |value|
          Baselines.xml_raw_facts(adapter, value)
        },
      )
      phases << Phase.new(
        name: "raw_emit", kind: "raw_baseline",
        prepare: -> { state[:raw_doc] = Baselines.parse_xml_raw(adapter, text) },
        callable: -> { Baselines.emit_xml_raw(adapter, state[:raw_doc]) },
        config: adapter_cfg,
        facts: ->(value) { { "bytes" => value.to_s.bytesize } },
      )
      phases << Phase.new(
        name: "adapter_parse", kind: "component",
        callable: -> { adapter_class.parse(text, {}) },
        config: adapter_cfg,
      )
      phases << Phase.new(
        name: "interpretive_hydrate", kind: "component",
        prepare: -> { state[:adapter_doc] = adapter_class.parse(text, {}) },
        callable: -> { model.of_xml(state[:adapter_doc], {}) },
        config: adapter_cfg,
      )

      if leptris && plan
        phases << Phase.new(
          name: "plan_compile_cold", kind: "plan_compile",
          callable: lambda {
            Lutaml::Xml::Leptris::PlanCompiler.invalidate_all!
            Lutaml::Xml::Leptris::PlanCompiler.compile(model, register)
          },
          config: adapter_cfg,
          facts: ->(value) { { "compiled" => !value.nil? } },
        )
        phases << Phase.new(
          name: "plan_compile_warm", kind: "plan_compile",
          callable: -> { Lutaml::Xml::Leptris::PlanCompiler.compile(model, register) },
          config: adapter_cfg,
          facts: ->(value) { { "compiled" => !value.nil? } },
        )
        phases << Phase.new(
          name: "complement_scan", kind: "component",
          prepare: -> { state[:raw_doc] = Baselines.parse_xml_raw(adapter, text) },
          callable: -> { Lutaml::Xml::Leptris::ComplementScanner.scan(state[:raw_doc], plan) },
          config: adapter_cfg,
          facts: lambda { |value|
            { "residue" => value.residue?,
              "child_complements" => value.child_complements.size }
          },
        )
        phases << Phase.new(
          name: "plan_walk", kind: "component",
          prepare: lambda {
            state[:raw_doc] = Baselines.parse_xml_raw(adapter, text)
            state[:walked] = plan[:descriptor].walk(state[:raw_doc].root)
          },
          callable: -> { plan[:descriptor].walk(state[:raw_doc].root) },
          config: adapter_cfg,
        )
        phases << Phase.new(
          name: "plan_hydrate", kind: "component",
          prepare: lambda {
            state[:raw_doc] = Baselines.parse_xml_raw(adapter, text)
            state[:walked] = plan[:descriptor].walk(state[:raw_doc].root)
          },
          callable: lambda {
            Lutaml::Xml::Leptris::PlanHydrator.call(
              model, plan, state[:walked],
              node: state[:raw_doc].root, register: register,
              declaration_plan_mode: :eager,
            )
          },
          config: adapter_cfg,
        )
        if serializable && !complement_merge
          phases << Phase.new(
            name: "plan_serialize", kind: "component",
            callable: -> { Lutaml::Xml::Leptris::PlanSerializer.call(object, plan, register) },
            config: adapter_cfg,
            facts: ->(value) { { "bytes" => value.to_s.bytesize } },
          )
        end
        if native_available
          phases << Phase.new(
            name: "native_plan_compile_cold", kind: "plan_compile",
            callable: lambda {
              Lutaml::Native.clear_cached_plans!
              Lutaml::Native.plan_for(model, :xml, register)
            },
            config: adapter_cfg,
            facts: lambda { |value|
              if value.is_a?(Lutaml::Native::PlanFailure)
                { "status" => "ineligible", "kind" => value.kind.to_s,
                  "reason" => value.reason.to_s[0, 160] }
              else
                { "status" => "plan", "hydration_compatible" => value.result.hydration_compatible,
                  "emission_compatible" => value.result.emission_compatible }
              end
            },
          )
          phases << Phase.new(
            name: "native_hydrate_xml", kind: "native",
            callable: lambda {
              result = Lutaml::Native.hydrate_xml_source(model, register, text, {})
              result.equal?(Lutaml::Native::NOT_HANDLED) ? :not_handled : result
            },
            config: adapter_cfg,
            facts: ->(value) { { "handled" => value != :not_handled } },
          )
          phases << Phase.new(
            name: "native_emit_xml", kind: "native",
            callable: lambda {
              result = Lutaml::Native.emit_xml_source(model, register, object, {})
              result.equal?(Lutaml::Native::NOT_HANDLED) ? :not_handled : result
            },
            config: adapter_cfg,
            facts: lambda { |value|
              { "handled" => value != :not_handled,
                "bytes" => value.is_a?(String) ? value.bytesize : nil }
            },
          )
        end
      end

      verification = verify_xml(model, text, expected_facts, facts_family, report, object, complement_merge, serializable)

      fresh = {
        "kind" => "xml",
        "model_file" => "benchmark/competitive/models/#{model_family == 'kv' ? 'kv_models' : 'xml_models'}.rb",
        "model_family" => model_family,
        "model_key" => model_key,
        "adapter" => adapter,
        "lane" => "native_auto",
        "fixture_path" => source_path,
        "requires" => ["lutaml/model"],
        "expected_facts" => expected_facts,
        "facts_family" => facts_family,
      }
      if model_family == "kv"
        # kv_models defines the clean repository mapping, not xml_models.
        fresh["model_file"] = "benchmark/competitive/models/kv_models.rb"
        fresh["model_key"] = "repository"
      end

      Workload.new(
        id: id, family: family, tier: tier, lane: adapter, slow: SLOW_TIERS.include?(tier),
        fixture: fixture, phases: phases, verification: verification, fresh: fresh,
      )
    end

    def verify_xml(model, text, expected_facts, facts_family, report, object, complement_merge, serializable)
      output = object.to_xml
      verification = {
        "complement_residue" => report ? report.residue? : nil,
        "complement_child_count" => report ? report.child_complements.size : nil,
        "complement_merge_required" => complement_merge,
        "plan_serializable" => serializable,
        "output_bytes" => output.to_s.bytesize,
      }
      if facts_family == "repository"
        facts = object_facts(object)
        output_text = output.to_s
        reparsed = model.from_xml(output_text)
        reparse_facts = object_facts(reparsed)
        verification["expected_facts"] = expected_facts
        verification["parsed_facts_match"] = facts == expected_facts
        verification["roundtrip_facts_match"] = reparse_facts == expected_facts
      end
      verification
    rescue StandardError => e
      { "error" => "#{e.class}: #{e.message}" }
    end

    # ------------------------------------------------------------- LML builder

    def build_lml_workloads
      require "lutaml/lml"
      lml = JSONUtil.read(File.join(FIXTURES_DIR, "manifest.json")).fetch("lml")
      lml_path = File.join(FIXTURES_DIR, lml.fetch("model"))
      valid_path = File.join(FIXTURES_DIR, lml.fetch("valid"))
      source = File.read(lml_path, encoding: "UTF-8")
      valid_json = File.read(valid_path, encoding: "UTF-8")
      classes = Lutaml::Lml.compile(source, namespace: Module.new)
      klass = classes.fetch("Publication")
      object = klass.from_json(valid_json)
      errors = object.validate

      phases = [
        Phase.new(
          name: "end_to_end_compile", kind: "end_to_end",
          callable: -> { Lutaml::Lml.compile(source, namespace: Module.new) },
          evidence: true,
          facts: ->(value) { { "classes" => value.keys.sort } },
        ),
        Phase.new(
          name: "end_to_end_parse_validate", kind: "end_to_end",
          callable: lambda {
            parsed = klass.from_json(valid_json)
            [parsed, parsed.validate]
          },
          config: { native_kv_lane: :auto }, evidence: true,
          facts: ->(value) { { "errors" => Array(value[1]).map(&:message) } },
        ),
        Phase.new(
          name: "generate_ruby", kind: "component",
          callable: -> { Lutaml::Lml.generate_ruby(source, namespace: "Bench::Generated") },
          facts: ->(value) { { "files" => value.keys.sort } },
        ),
        Phase.new(
          name: "hydrate", kind: "component",
          callable: -> { klass.from_json(valid_json) },
          config: { native_kv_lane: :auto },
        ),
        Phase.new(
          name: "validate", kind: "component",
          callable: -> { object.validate },
          facts: ->(value) { { "errors" => Array(value).map(&:message) } },
        ),
        Phase.new(
          name: "serialize", kind: "component",
          callable: -> { object.to_json },
          config: { native_kv_lane: :auto },
          facts: ->(value) { { "bytes" => value.to_s.bytesize } },
        ),
        Phase.new(
          name: "json_parse", kind: "raw_baseline",
          callable: -> { JSON.parse(valid_json) },
          facts: ->(value) { { "class" => value.class.name } },
        ),
      ]

      output = object.to_json
      verification = {
        "expected_facts" => lml["expected_facts"],
        "parsed_facts_match" => lml_facts(object) == lml["expected_facts"],
        "valid_errors" => Array(errors).map(&:message),
        "output_bytes" => output.to_s.bytesize,
      }
      fresh = {
        "kind" => "lml",
        "requires" => ["lutaml/model", "lutaml/lml"],
        "lml_path" => lml_path,
        "valid_path" => valid_path,
        "expected_facts" => lml["expected_facts"],
      }
      [Workload.new(
        id: "lml/publication", family: "lml", tier: "small", lane: "auto",
        slow: false,
        fixture: {
          "id" => "lml/publication", "format" => "lml", "scale" => "small",
          "path" => Files.relative_to_repo(lml_path),
          "bytes" => File.size(lml_path), "sha256" => Files.sha256(lml_path),
        },
        phases: phases, verification: verification, fresh: fresh,
      )]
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

    # ------------------------------------------------------------- RDF builder

    def build_rdf_workloads(entries, families, scales)
      return [] unless families.include?("rdf")

      require_relative "../models/rdf_models"
      model = CompetitiveBench::RdfModels::Concept
      scales.each_with_object([]) do |scale, workloads|
        entry = entries.fetch("turtle/#{scale}")
        path = entry.fetch("path")
        text = File.read(path, encoding: "UTF-8")
        instance = model.from_turtle(text)
        graph = Baselines.parse_kv("rdf_turtle", "turtle", text)
        phases = [
          Phase.new(
            name: "end_to_end_from_turtle", kind: "end_to_end",
            callable: -> { model.from_turtle(text) },
            evidence: true,
            facts: ->(value) { { "class" => value.class.name } },
          ),
          Phase.new(
            name: "end_to_end_to_turtle", kind: "end_to_end",
            callable: -> { instance.to_turtle },
            evidence: true,
            facts: ->(value) { { "bytes" => value.to_s.bytesize } },
          ),
          Phase.new(
            name: "raw_parse", kind: "raw_baseline",
            callable: -> { Baselines.parse_kv("rdf_turtle", "turtle", text) },
            facts: ->(value) { Baselines.turtle_graph_facts(value) },
          ),
          Phase.new(
            name: "raw_emit", kind: "raw_baseline",
            callable: -> { Baselines.dump_kv("rdf_turtle", "turtle", graph) },
            facts: ->(value) { { "bytes" => value.to_s.bytesize } },
          ),
          Phase.new(
            name: "adapter_parse", kind: "component",
            callable: -> { Lutaml::Turtle::Adapter.parse(text) },
            facts: ->(value) { Baselines.turtle_graph_facts(value) },
          ),
          Phase.new(
            name: "hydrate", kind: "component",
            callable: -> { model.of_turtle(graph, {}) },
          ),
          Phase.new(
            name: "as_turtle", kind: "component",
            callable: -> { model.as_turtle(instance) },
            facts: ->(value) { { "bytes" => value.to_s.bytesize } },
          ),
        ]
        output = instance.to_turtle
        regraph = Baselines.parse_kv("rdf_turtle", "turtle", output)
        verification = {
          "expected_facts" => entry["expected_facts"],
          "parsed_facts_match" => FormatFixtures.concept_facts(instance) == entry["expected_facts"],
          "raw_graph_facts" => Baselines.turtle_graph_facts(regraph),
          "raw_graph_facts_match" => Baselines.turtle_graph_facts(regraph) == entry["raw_facts"],
          "output_bytes" => output.to_s.bytesize,
        }
        fresh = {
          "kind" => "turtle",
          "requires" => ["lutaml/model", "lutaml/turtle"],
          "model_file" => "benchmark/competitive/models/rdf_models.rb",
          "model_family" => "rdf",
          "model_key" => "concept",
          "fixture_path" => path,
          "expected_facts" => entry["expected_facts"],
        }
        workloads << Workload.new(
          id: "rdf/turtle/#{scale}", family: "rdf", tier: scale, lane: "ruby",
          slow: SLOW_TIERS.include?(scale),
          fixture: {
            "id" => "turtle/#{scale}", "format" => "turtle", "scale" => scale,
            "path" => Files.relative_to_repo(path), "bytes" => text.bytesize,
            "sha256" => entry["sha256"],
          },
          phases: phases, verification: verification, fresh: fresh,
        )
      end
    end

    # ----------------------------------------------------------- phase running

    def run_workload(workload, opts, scratch)
      gc_start = ProcessStats.gc_snapshot
      rss_start = ProcessStats.current_rss_kb
      phases = {}
      workload.phases.each do |phase|
        measured = measure_phase(phase, samples: opts[:samples], warmup: opts[:warmup])
        if opts[:evidence] && phase.evidence &&
            (opts[:evidence_large] || !workload.slow)
          measured["evidence"] = collect_evidence(phase)
        end
        phases[phase.name] = measured
      end
      gc_end = ProcessStats.gc_snapshot
      result = {
        "id" => workload.id,
        "family" => workload.family,
        "tier" => workload.tier,
        "lane" => workload.lane,
        "slow" => workload.slow,
        "fixture" => workload.fixture,
        "verification" => workload.verification,
        "gc_totals" => gc_totals(gc_start, gc_end),
        "rss_kb" => {
          "before" => rss_start,
          "after" => ProcessStats.current_rss_kb,
          "peak" => ProcessStats.peak_rss_kb,
        },
        "phases" => phases,
      }
      if opts[:fresh] && workload.fresh
        result["fresh_process"] = run_fresh_probe(workload, opts, scratch)
        if opts[:evidence] &&
            (opts[:evidence_large] || !workload.slow) &&
            !%w[lml].include?(workload.fresh["kind"])
          result["first_use_evidence"] = run_fresh_evidence(workload, opts, scratch)
        end
      end
      result
    rescue StandardError => e
      {
        "id" => workload.id, "family" => workload.family, "tier" => workload.tier,
        "lane" => workload.lane, "fixture" => workload.fixture,
        "error" => "#{e.class}: #{e.message}", "phases" => {},
      }
    end

    def gc_totals(gc_start, gc_end)
      {
        "start" => gc_start,
        "end" => gc_end,
        "allocated_delta" => gc_end["total_allocated_objects"] - gc_start["total_allocated_objects"],
        "freed_delta" => gc_end["total_freed_objects"] - gc_start["total_freed_objects"],
        "major_gc_delta" => gc_end["major_gc_count"] - gc_start["major_gc_count"],
        "minor_gc_delta" => gc_end["minor_gc_count"] - gc_start["minor_gc_count"],
        "gc_count_delta" => gc_end["gc_count"] - gc_start["gc_count"],
        "heap_live_slots_delta" => gc_end["heap_live_slots"] - gc_start["heap_live_slots"],
      }
    end

    def measure_phase(phase, samples:, warmup:)
      rows = []
      last = nil
      with_config(phase.config) do
        warmup.times do
          phase.prepare&.call
          phase.callable.call
        end
        samples.times do
          phase.prepare&.call
          row, last = timed_sample { phase.callable.call }
          rows << row
        end
        facts = if phase.facts
                  json_safe(phase.facts.call(last))
                end
        {
          "name" => phase.name,
          "kind" => phase.kind,
          "status" => "ok",
          "notes" => phase.notes,
          "samples" => rows,
          "summary" => summarize_samples(rows),
          "facts" => facts,
        }.compact
      end
    rescue StandardError => e
      {
        "name" => phase.name,
        "kind" => phase.kind,
        "status" => "failed",
        "errors" => ["#{e.class}: #{e.message}"],
        "backtrace" => Array(e.backtrace).first(5),
        "notes" => phase.notes,
        "samples" => rows,
        "summary" => rows.empty? ? nil : summarize_samples(rows),
      }.compact
    end

    def timed_sample
      GC.start
      gc_before = GC.stat(:total_allocated_objects)
      heap_before = GC.stat(:heap_live_slots)
      GC.disable
      cpu0 = ProcessStats.cpu_time
      wall0 = ProcessStats.wall_time
      value = yield
      cpu1 = ProcessStats.cpu_time
      wall1 = ProcessStats.wall_time
      allocs = GC.stat(:total_allocated_objects) - gc_before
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

    def summarize_samples(rows)
      cpu = rows.map { |row| row["cpu_ms"] }.compact
      wall = rows.map { |row| row["wall_ms"] }.compact
      allocs = rows.map { |row| row["allocs"] }.compact
      {
        "sample_count" => rows.length,
        "median_cpu_ms" => round3(Stats.median(cpu)),
        "min_cpu_ms" => round3(cpu.min),
        "mean_cpu_ms" => round3(Stats.mean(cpu)),
        "median_wall_ms" => round3(Stats.median(wall)),
        "min_wall_ms" => round3(wall.min),
        "median_allocs" => allocs.empty? ? nil : Stats.median(allocs).round,
        "min_allocs" => allocs.min,
        "max_allocs" => allocs.max,
      }
    end

    def collect_evidence(phase)
      with_config(phase.config) do
        phase.prepare&.call
        sites = PhaseEvidence.allocation_sites(limit: 25, repo_root: REPO_ROOT) do
          phase.callable.call
        end
        phase.prepare&.call
        calls = PhaseEvidence.method_calls(limit: 25) do
          phase.callable.call
        end
        { "allocation_sites" => sites, "method_calls" => calls }
      end
    rescue StandardError => e
      { "error" => "#{e.class}: #{e.message}" }
    end

    # ----------------------------------------------------------- fresh process

    def run_fresh_probe(workload, opts, scratch)
      job = workload.fresh.dup
      safe = workload.id.gsub(/[^A-Za-z0-9_.-]+/, "_")
      result_path = File.join(scratch, "fresh-#{safe}.json")
      job_path = File.join(scratch, "fresh-#{safe}.job.json")
      job["result_path"] = result_path
      job["repo_root"] = REPO_ROOT
      job["mode"] = "workload"
      JSONUtil.write(job_path, job)
      cmd = [RbConfig.ruby, "-I", File.join(REPO_ROOT, "lib"), CHILD_WORKER, job_path]
      res = Subprocess.run(cmd, timeout: opts[:timeout])
      parsed = File.exist?(result_path) ? JSONUtil.read(result_path) : nil
      out = parsed || {
        "error" => res.timed_out ? "child timed out after #{opts[:timeout]}s" :
          "child exited #{res.exitstatus.inspect}: #{res.stderr.to_s.strip[0, 400]}",
        "backtrace" => [],
      }
      out["process_wall_ms"] = res.wall_ms.round(3)
      out["exitstatus"] = res.exitstatus
      out["timed_out"] = res.timed_out
      out["stderr_tail"] = res.stderr.to_s[-500..] if !res.stderr.to_s.empty?
      out
    end

    def run_fresh_evidence(workload, opts, scratch)
      job = workload.fresh.dup
      safe = workload.id.gsub(/[^A-Za-z0-9_.-]+/, "_")
      result_path = File.join(scratch, "first-use-evidence-#{safe}.json")
      job_path = File.join(scratch, "first-use-evidence-#{safe}.job.json")
      job["result_path"] = result_path
      job["repo_root"] = REPO_ROOT
      job["mode"] = "first_use_evidence"
      JSONUtil.write(job_path, job)
      cmd = [RbConfig.ruby, "-I", File.join(REPO_ROOT, "lib"), CHILD_WORKER, job_path]
      res = Subprocess.run(cmd, timeout: opts[:timeout])
      parsed = File.exist?(result_path) ? JSONUtil.read(result_path) : nil
      out = parsed || {
        "error" => res.timed_out ? "child timed out after #{opts[:timeout]}s" :
          "child exited #{res.exitstatus.inspect}: #{res.stderr.to_s.strip[0, 400]}",
      }
      out["process_wall_ms"] = res.wall_ms.round(3)
      out["exitstatus"] = res.exitstatus
      out["timed_out"] = res.timed_out
      out["stderr_tail"] = res.stderr.to_s[-500..] if !res.stderr.to_s.empty?
      out
    end


    # ------------------------------------------------------------- output

    def write_outputs(result, opts)
      base = File.join(File.expand_path(opts[:output_dir]), opts[:output_name])
      json_path = "#{base}.json"
      md_path = "#{base}.md"
      result["outputs"] = {
        "json" => Files.relative_to_repo(json_path),
        "markdown" => Files.relative_to_repo(md_path),
      }
      JSONUtil.write(json_path, result)
      File.write(md_path, PhaseReport.render(result))
    end

    def print_summary(result, opts)
      errors = result.dig("totals", "errors")
      puts "Phase profile: #{result['workloads'].length} workloads, " \
           "#{result['loads'].length} load targets, errors=#{errors}"
      puts "  JSON: #{result.dig('outputs', 'json')}"
      puts "  Markdown: #{result.dig('outputs', 'markdown')}"
      status = result.dig("environment", "load_status", "status")
      if result.dig("environment", "load_caveat")
        load = Array(result.dig("environment", "load_average", "start")).join(" ")
        puts "  HOST LOADED (load average #{load}); treat wall/CPU as directional, allocations as deterministic"
      else
        puts "  host load status: #{status}"
      end
      result["workloads"].each do |workload|
        next unless workload["error"]

        puts "  WORKLOAD ERROR #{workload['id']}: #{workload['error']}"
      end
    end

    def round3(value)
      value.nil? ? nil : value.to_f.round(3)
    end

    def json_safe(value)
      case value
      when Hash
        value.each_with_object({}) { |(k, v), h| h[k.to_s] = json_safe(v) }
      when Array
        value.map { |item| json_safe(item) }
      when String, Integer, Float, TrueClass, FalseClass, NilClass
        value
      when Symbol
        value.to_s
      else
        value.to_s
      end
    end
  end
end
