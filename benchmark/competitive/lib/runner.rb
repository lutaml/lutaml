# frozen_string_literal: true

# Orchestration for the competitive benchmark harness.

require "fileutils"
require "optparse"
require "tmpdir"

require_relative "harness"
require_relative "environment"
require_relative "gates"
require_relative "markdown"
require_relative "process_stats"
require_relative "format_fixtures"
require_relative "baselines"
require_relative "load_probes"
require_relative "sota_targets"
require_relative "iso10303"

module CompetitiveBench
  class Runner
    SCHEMA = "lutaml-competitive-benchmark-v1"
    SUITES = %w[xml multilang standards formats].freeze
    EXTRA_SELECTIONS = %w[iso10303].freeze

    LANE_META = {
      "lutaml-ruby-leptris" => {
        tool: "LutaML Ruby (leptris adapter)", tool_family: "lutaml",
        runtime: "ruby", adapter: "leptris"
      },
      "lutaml-ruby-nokogiri" => {
        tool: "LutaML Ruby (Nokogiri adapter)", tool_family: "lutaml",
        runtime: "ruby", adapter: "nokogiri"
      },
      "lutaml-ruby-lml" => {
        tool: "LutaML Ruby (LML)", tool_family: "lutaml", runtime: "ruby"
      },
      "lutaml-python" => {
        tool: "LutaML Python (Rust bindings)", tool_family: "lutaml", runtime: "python"
      },
      "lutaml-typescript" => {
        tool: "LutaML TypeScript", tool_family: "lutaml", runtime: "typescript"
      },
      "lutaml-rust" => {
        tool: "LutaML Rust (lutaml-rs)", tool_family: "lutaml", runtime: "rust"
      },
      "pydantic" => {
        tool: "Pydantic", tool_family: "competitor", runtime: "python"
      },
      "msgspec" => {
        tool: "msgspec", tool_family: "competitor", runtime: "python"
      },
      "linkml" => {
        tool: "LinkML", tool_family: "competitor", runtime: "python"
      },
      "xsdata" => {
        tool: "xsdata", tool_family: "competitor", runtime: "python"
      },
      "datamodel_codegen" => {
        tool: "datamodel-code-generator", tool_family: "competitor",
        runtime: "python"
      },
      "polyxml" => {
        tool: "PolyXML", tool_family: "competitor", runtime: "node"
      },
      "lutaml-ruby-kv-auto" => {
        tool: "LutaML Ruby (native KV auto)", tool_family: "lutaml", runtime: "ruby"
      },
      "lutaml-ruby-kv-ruby" => {
        tool: "LutaML Ruby (Ruby KV lane)", tool_family: "lutaml", runtime: "ruby"
      },
      "lutaml-ruby-turtle" => {
        tool: "LutaML Ruby (Turtle)", tool_family: "lutaml", runtime: "ruby"
      },
    }.freeze

    def initialize(options)
      @options = options
      @job_seq = 0
      @scratch = nil
      @rust_build_error = nil
      resolve_paths
    end

    def run
      Dir.mktmpdir("lutaml-competitive-") do |scratch|
        @scratch = scratch
        @manifest = JSONUtil.read(File.join(FIXTURES_DIR, "manifest.json"))
        @fixtures = Files.fixture_info(@manifest)
        @env = Environment.collect(
          python: @options[:python],
          node: @options[:node],
          node_modules: @options[:node_modules],
          rust_worker: @options[:rust_worker],
        )
        @env["lutaml"] = { "library_version" => Environment.library_version }
        @iso_probe = Iso10303.probe(iso_paths)
        @availability = build_availability

        suites = []
        suites << guarded_suite("xml") { run_xml_suite } if suite_selected?("xml")
        suites << guarded_suite("multilang") { run_multilang_suite } if suite_selected?("multilang")
        suites << guarded_suite("standards") { run_standards_suite } if suite_selected?("standards")
        suites << guarded_suite("formats") { run_formats_suite } if suite_selected?("formats")
        @loads = if load_probes_enabled?
                   LoadProbes.run(
                     samples: [@options[:samples], 2].min,
                     timeout: @options[:timeout],
                   )
                 else
                   []
                 end
        @external_workloads = if iso10303_requested?
                                Iso10303.measure(
                                  all_paths: iso_paths,
                                  run_part41: @options[:iso10303_run_part41],
                                  run_srl: @options[:iso10303_run_srl],
                                  timeout: @options[:iso10303_timeout] || 1800,
                                  workers: @options[:iso10303_workers] || 1,
                                )
                              else
                                []
                              end

        preserve_artifacts(suites)
        @env["load_average_end"] = ProcessStats.load_average
        logical = @env.dig("cpu", "logical_count")
        @env["load_status"] = ProcessStats.load_status(
          @env["load_average"], logical
        ).merge("logical_cpus" => logical)
        @env["load_caveat"] = @env["load_status"]["status"] == "loaded"
        result = assemble_result(suites)
        result["targets"] = SotaTargets.evaluate(result)
        write_outputs(result)
        print_summary(result)
        exit_code(result)
      end
    end

    private

    def resolve_paths
      @options[:output_dir] = File.expand_path(@options[:output_dir] || DEFAULT_OUTPUT_DIR)
      @options[:samples] = Integer(@options[:samples] || 3)
      @options[:warmup] = Integer(@options[:warmup] || 1)
      @options[:timeout] = Integer(@options[:timeout] || 240)
      @options[:python] ||= ENV["BENCH_PYTHON"]
      @options[:python] ||= default_python
      @options[:node] ||= ENV["BENCH_NODE"]
      @options[:node] ||= "node"
      @options[:node_modules] ||= ENV["BENCH_NODE_MODULES"] || default_node_modules
      @options[:rust_worker] ||= ENV["BENCH_RUST_WORKER"] || default_rust_worker
      build_rust_worker if @options[:build_rust] && !@options[:no_rust]
    end

    def default_python
      venv = File.join(ROOT, ".venv", "bin", "python")
      File.executable?(venv) ? venv : "python3"
    end

    def default_node_modules
      candidate = File.join(ROOT, ".competitors", "node_modules")
      Dir.exist?(candidate) ? candidate : nil
    end

    def default_rust_worker
      File.join(WORKERS_DIR, "rust_worker", "target", "release",
                "lutaml-bench-worker")
    end

    def build_rust_worker
      dir = File.join(WORKERS_DIR, "rust_worker")
      res = Subprocess.run(["cargo", "build", "--release"], timeout: 600, chdir: dir)
      return if res.success?

      @rust_build_error = if res.timed_out
                            "cargo build --release timed out"
                          else
                            "cargo build --release failed (exit #{res.exitstatus}): " \
                              "#{res.stderr.to_s.strip[-500..]}"
                          end
    rescue StandardError => e
      @rust_build_error = "#{e.class}: #{e.message}"
    end

    def suite_selected?(name)
      @options[:only].nil? || @options[:only].include?(name)
    end

    def load_probes_enabled?
      @options[:only].nil? || @options[:only].include?("formats")
    end

    def iso10303_requested?
      @options[:iso10303] || @options[:iso10303_run_part41] ||
        @options[:iso10303_run_srl]
    end

    def iso_paths
      Iso10303.paths(root: @options[:iso10303_root])
    end

    def availability_entry(tool, label, runtime, available, version: nil,
                           reason: nil, probe: nil, probe_command: nil)
      {
        "tool" => tool,
        "label" => label,
        "runtime" => runtime,
        "status" => available ? "available" : "unavailable",
        "version" => version,
        "reason" => reason,
        "probe" => probe,
        "probe_command" => probe_command,
      }
    end

    def build_availability
      entries = []
      lib_version = @env.dig("lutaml", "library_version")
      entries << availability_entry(
        "lutaml-ruby-lml", "LutaML Ruby", "ruby", !lib_version.nil?,
        version: lib_version,
        probe: "repository lib/lutaml/model/version.rb",
      )
      leptris_version = @env.dig("gems", "leptris")
      entries << availability_entry(
        "lutaml-ruby-leptris", "LutaML Ruby (leptris adapter)", "ruby",
        !leptris_version.nil?,
        version: leptris_version,
        reason: leptris_version ? nil : "leptris gem not installed",
        probe: "Gem::Specification lutaml/#{lib_version} + leptris/#{leptris_version}",
      )
      nokogiri_version = @env.dig("gems", "nokogiri")
      entries << availability_entry(
        "lutaml-ruby-nokogiri", "LutaML Ruby (Nokogiri adapter)", "ruby",
        !nokogiri_version.nil?,
        version: nokogiri_version,
        reason: nokogiri_version ? nil : "nokogiri gem not installed",
        probe: "Gem::Specification nokogiri/#{nokogiri_version}",
      )

      native = @env["ruby_native"] || {}
      native_available = native["loaded"] == true && native["kv_plan"] == true
      native_reason = if native_available
                        nil
                      elsif native["error"]
                        "native probe failed: #{native['error']}"
                      elsif native["loaded"] != true
                        "bundled native extension not loaded; run bundle exec rake compile"
                      else
                        "native extension loaded without the KV plan capability"
                      end
      entries << availability_entry(
        "lutaml-ruby-kv-native", "LutaML Ruby (native KV auto)", "ruby",
        native_available,
        version: native["version"],
        reason: native_reason,
        probe: native["probe_command"] || "ruby -Ilib -e <native extension probe>",
      )
      entries << availability_entry(
        "lutaml-ruby-kv-ruby", "LutaML Ruby (Ruby KV lane)", "ruby",
        !lib_version.nil?,
        version: lib_version,
        probe: "Config.native_kv_lane = :ruby",
      )
      entries << availability_entry(
        "lutaml-ruby-turtle", "LutaML Ruby (Turtle)", "ruby",
        !lib_version.nil?,
        version: lib_version,
        probe: "lutaml/turtle + rdf-turtle",
      )

      Baselines::PROBE_ENGINES.each do |engine|
        probe = Baselines.probe(engine)
        entries << availability_entry(
          "raw-#{engine}",
          "Raw #{probe['label']} (no model binding)",
          "ruby",
          probe["status"] == "available",
          version: probe["version"],
          reason: probe["reason"],
          probe: probe["probe"],
        )
      end

      iso_probe = @iso_probe
      part41_reason = if iso_probe.dig("part41", "status") != "available"
                        iso_probe.dig("part41", "reason")
                      elsif !iso10303_requested?
                        "available; pass --iso10303 to ingest the report/log or " \
                          "--iso10303-run-part41 to run the build"
                      end
      entries << availability_entry(
        "iso10303-part41", "ISO 10303 part41 build (MXG, external)", "mxg",
        iso_probe.dig("part41", "status") == "available",
        reason: part41_reason,
        probe: iso_probe.dig("part41", "command"),
      )
      srl_reason = if iso_probe.dig("srl", "status") != "available"
                     iso_probe.dig("srl", "reason")
                   elsif !iso10303_requested?
                     "available; pass --iso10303 (with ISO10303_SRL_PEAK_JSON) or " \
                       "--iso10303-run-srl to measure the full SRL build"
                   end
      entries << availability_entry(
        "iso10303-srl", "ISO 10303 SRL build (MXG, external)", "mxg",
        iso_probe.dig("srl", "status") == "available",
        reason: srl_reason,
        probe: iso_probe.dig("srl", "command"),
      )

      python = @env["python"] || {}
      py_reason_base = "not installed in #{@options[:python]}"
      {
        "lutaml" => "lutaml-python",
        "pydantic" => "pydantic",
        "msgspec" => "msgspec",
        "linkml" => "linkml",
        "xsdata" => "xsdata",
        "datamodel_code_generator" => "datamodel_codegen",
      }.each do |pkg, key|
        info = python.dig("packages", pkg) || { "available" => false }
        available = info["available"] == true
        reason = if available
                   nil
                 elsif python["error"]
                   "Python probe failed: #{python['error']}"
                 else
                   "#{py_reason_base}; run benchmark/competitive/setup_competitors.rb"
                 end
        entries << availability_entry(
          key, LANE_META.fetch(key, { tool: key })[:tool] || key, "python",
          available,
          version: info["version"],
          reason: reason,
          probe: "importlib.util.find_spec(#{pkg.inspect})",
          probe_command: python["probe_command"],
        )
      end

      node = @env["node"] || {}
      {
        "lutaml" => "lutaml-typescript",
      }.each do |pkg, key|
        info = node.dig("packages", pkg) || { "available" => false }
        available = info["available"] == true
        entries << availability_entry(
          key, LANE_META.fetch(key)[:tool], "node", available,
          version: info["version"],
          reason: available ? nil : "npm package lutaml not installed in node_modules; run benchmark/competitive/setup_competitors.rb",
          probe: "package.json lookup in #{@options[:node_modules] || 'module search path'}",
          probe_command: node["executable"] ? "#{node['executable']} --version" : nil,
        )
      end

      polyxml_info = [node.dig("packages", "@polyxml/node"),
                      node.dig("packages", "polyxml")].compact.find { |info| info["available"] }
      entries << availability_entry(
        "polyxml", "PolyXML", "node", !polyxml_info.nil?,
        version: polyxml_info && polyxml_info["version"],
        reason: polyxml_info ? nil : "PolyXML npm package not installed in node_modules",
        probe: "package.json lookup for @polyxml/node or polyxml",
      )

      rust = @env["rust"] || {}
      rust_available = rust["worker_built"] == true && !@options[:no_rust]
      rust_reason = if rust_available
                      nil
                    elsif @options[:no_rust]
                      "disabled by --no-rust"
                    elsif @rust_build_error
                      @rust_build_error
                    else
                      "worker binary not built at #{@options[:rust_worker]}; run cargo build --release in benchmark/competitive/workers/rust_worker or pass --build-rust"
                    end
      entries << availability_entry(
        "lutaml-rust", "LutaML Rust (lutaml-rs =0.1.8)", "rust", rust_available,
        version: rust_available ? "0.1.8" : nil,
        reason: rust_reason,
        probe: "cargo/rustc: #{rust['cargo'] || 'missing'}, #{rust['rustc'] || 'missing'}",
      )

      entries << {
        "tool" => "fern",
        "label" => "Fern (Fern-style API SDK generator)",
        "runtime" => "node",
        "status" => "not_applicable",
        "version" => nil,
        "reason" => "Fern generates API SDKs from API definitions; it does not consume LML or XSD " \
                    "model schemas, so it has no comparable data-binding workload.",
        "probe" => "excluded by scope",
        "probe_command" => nil,
      }
      entries
    end

    def available?(tool)
      entry = @availability.find { |e| e["tool"] == tool }
      entry && entry["status"] == "available"
    end

    def availability_version(tool)
      entry = @availability.find { |e| e["tool"] == tool }
      entry && entry["version"]
    end

    # ------------------------------------------------------------- utilities

    def next_job_id(prefix)
      @job_seq += 1
      "#{prefix}-#{@job_seq}"
    end

    def invoke_worker(worker, specs, extra = {})
      job_id = extra.delete("job_id") || next_job_id(worker)
      job_path = File.join(@scratch, "#{job_id}.job.json")
      result_path = File.join(@scratch, "#{job_id}.result.json")
      job = {
        "result_path" => result_path,
        "scratch_dir" => @scratch,
        "fixtures_dir" => FIXTURES_DIR,
        "manifest_path" => File.join(FIXTURES_DIR, "manifest.json"),
        "samples" => @options[:samples],
        "warmup" => @options[:warmup],
        "cases" => specs,
      }.merge(extra)
      JSONUtil.write(job_path, job)
      cmd, env = worker_command(worker, job_path)
      res = Subprocess.run(cmd, timeout: @options[:timeout], env: env)
      if File.exist?(result_path)
        parsed = JSONUtil.read(result_path)
        parsed["_process_wall_ms"] = res.wall_ms.round(3)
        parsed["_stderr_tail"] = res.stderr.to_s[-1000..] if !res.stderr.to_s.empty?
        parsed
      else
        reason = if res.timed_out
                   "worker timed out after #{@options[:timeout]}s"
                 else
                   "worker exited #{res.exitstatus.inspect}: #{res.stderr.to_s.strip[0, 500]}"
                 end
        {
          "worker" => worker,
          "worker_error" => reason,
          "_process_wall_ms" => res.wall_ms.round(3),
          "cases" => specs.map do |spec|
            {
              "id" => spec["id"],
              "status" => "failed",
              "errors" => [reason],
              "metrics" => {},
              "facts" => {},
              "artifacts" => {},
              "gates" => [],
              "unsupported" => [],
            }
          end,
        }
      end
    end

    def worker_command(worker, job_path)
      node_env = {}
      node_env["BENCH_NODE_MODULES"] = @options[:node_modules] if @options[:node_modules]
      case worker
      when "ruby"
        [[RbConfig.ruby, File.join(WORKERS_DIR, "ruby_worker.rb"), job_path], {}]
      when "python_lutaml"
        [[@options[:python], File.join(WORKERS_DIR, "python_lutaml_worker.py"),
          job_path], {}]
      when "python_competitors"
        [[@options[:python],
          File.join(WORKERS_DIR, "python_competitors_worker.py"), job_path], {}]
      when "node_lutaml"
        [[@options[:node], File.join(WORKERS_DIR, "node_lutaml_worker.mjs"),
          job_path], node_env]
      when "node_polyxml"
        [[@options[:node], File.join(WORKERS_DIR, "node_polyxml_worker.mjs"),
          job_path], node_env]
      when "rust"
        [[@options[:rust_worker], job_path], {}]
      else
        raise ArgumentError, "unknown worker #{worker.inspect}"
      end
    end

    def cases_by_id(result)
      Array(result["cases"]).each_with_object({}) { |c, h| h[c["id"]] = c }
    end

    def tool_version_for(lane, worker_result = nil)
      case lane
      when "lutaml-ruby-lml", "lutaml-ruby-leptris", "lutaml-ruby-nokogiri",
           "lutaml-ruby-kv-auto", "lutaml-ruby-kv-ruby", "lutaml-ruby-turtle"
        @env.dig("lutaml", "library_version") || worker_result&.dig("tool_version")
      when "lutaml-python"
        availability_version("lutaml-python") || worker_result&.dig("tool_version")
      when "lutaml-typescript"
        availability_version("lutaml-typescript") || worker_result&.dig("tool_version")
      when "lutaml-rust"
        worker_result&.dig("tool_version") || availability_version("lutaml-rust")
      else
        availability_version(lane)
      end
    end

    def lane_meta(lane, worker_result = nil)
      base = LANE_META[lane]
      if base.nil? && lane.to_s.start_with?("raw-")
        availability = @availability.find { |e| e["tool"] == lane }
        base = {
          tool: availability&.fetch("label", nil) || "Raw #{lane.delete_prefix('raw-')} (no model binding)",
          tool_family: "baseline",
          runtime: "ruby",
        }
      end
      raise KeyError, "unknown lane #{lane.inspect}" if base.nil?

      JSONUtil.deep_stringify(
        base.merge(tool_version: tool_version_for(lane, worker_result))
      )
    end

    def fixture_path(entry, key = "path")
      File.join(FIXTURES_DIR, entry.fetch(key))
    end

    def raw_xml_engines
      %w[leptris nokogiri rexml ox].select { |engine| available?("raw-#{engine}") }
    end

    def xml_fixture_entry(id)
      @manifest.fetch("xml").find { |entry| entry["id"] == id }
    end

    def phase_summaries(phases)
      return nil unless phases.is_a?(Hash) && !phases.empty?

      phases.each_with_object({}) do |(name, phase), out|
        out[name] = if phase["samples"].is_a?(Array) && !phase["samples"].empty?
                      summarize_samples(phase["samples"])
                    elsif phase.key?("median_cpu_ms") || phase.key?("cpu_ms")
                      {
                        "sample_count" => phase["samples"].is_a?(Array) ? phase["samples"].length : 1,
                        "median_cpu_ms" => Stats.round(phase["median_cpu_ms"] || phase["cpu_ms"]),
                        "min_cpu_ms" => Stats.round(phase["min_cpu_ms"] || phase["cpu_ms"]),
                        "median_wall_ms" => Stats.round(phase["median_wall_ms"] || phase["wall_ms"]),
                        "median_allocs" => phase["median_allocs"],
                      }
                    else
                      phase
                    end
      end
    end

    def throughput_info(operation, input_bytes, output_bytes)
      case operation
      when "parse", "roundtrip", "mutate", "json_parse_validate", "parse_validate",
           "validate", "json_roundtrip"
        [input_bytes, "input_bytes"]
      when "serialize"
        [output_bytes, "output_bytes"]
      end
    end

    def summarize_samples(samples, operation: nil, input_bytes: nil, output_bytes: nil)
      return nil if samples.nil? || samples.empty?

      cpu = samples.map { |s| s["cpu_ms"] }.compact
      wall = samples.map { |s| s["wall_ms"] }.compact
      allocs = samples.map { |s| s["allocs"] }.compact
      summary = {
        "sample_count" => samples.length,
        "median_cpu_ms" => Stats.round(Stats.median(cpu)),
        "min_cpu_ms" => Stats.round(cpu.min),
        "mean_cpu_ms" => Stats.round(Stats.mean(cpu)),
        "median_wall_ms" => Stats.round(Stats.median(wall)),
        "min_wall_ms" => Stats.round(wall.min),
        "median_allocs" => allocs.empty? ? nil : Stats.median(allocs).round,
      }
      if summary["median_cpu_ms"] && summary["median_cpu_ms"].to_f.positive?
        summary["ops_per_sec"] = Stats.round(1000.0 / summary["median_cpu_ms"], 2)
        bytes, basis = throughput_info(operation, input_bytes, output_bytes)
        if bytes && bytes.positive?
          summary["throughput_mb_s"] =
            Stats.round((bytes / 1_000_000.0) / (summary["median_cpu_ms"] / 1000.0), 3)
          summary["throughput_basis"] = basis
          summary["throughput_bytes"] = bytes
        end
      end
      summary
    end

    def normalize_metrics(spec, raw, meta)
      metrics = JSONUtil.deep_stringify(raw["metrics"] || {})
      operation = spec["operation"] || spec["kind"]
      input_bytes = metrics["input_bytes"] || spec["input_bytes"]
      output_bytes = metrics["output_bytes"]
      raw_samples = metrics["samples"]
      if raw_samples.is_a?(Array) && !raw_samples.empty?
        metrics["summary"] = summarize_samples(
          raw_samples, operation: operation,
          input_bytes: input_bytes, output_bytes: output_bytes
        )
      end
      if metrics["phases"].is_a?(Hash)
        metrics["phase_summaries"] = phase_summaries(metrics["phases"])
      end
      metrics
    end

    def apply_gates(spec, raw, meta, fixture_entry:, expected_facts:,
                    fidelity: true, extra_gates: [], extra_unsupported: [])
      gates = Array(raw["gates"]).map { |g| JSONUtil.deep_stringify(g) }
      gates.concat(extra_gates)
      unsupported = Array(raw["unsupported"]).map { |u| JSONUtil.deep_stringify(u) }
      unsupported.concat(extra_unsupported)
      artifacts = JSONUtil.deep_stringify(raw["artifacts"] || {})
      output_path = artifacts["output_path"] || artifacts["instance_output_path"]
      facts = JSONUtil.deep_stringify(raw["facts"] || {})

      if raw["status"] == "ok" && fixture_entry && fidelity
        fidelity_hash = fixture_entry["fidelity"]
        if fidelity_hash
          fidelity_hash = fidelity_hash.dup
          fidelity_hash.delete("tree_equivalent") if spec["operation"] == "mutate" ||
                                                     spec["mutate_id"]
          if output_path && File.exist?(output_path)
            gates.concat(Gates.evaluate_fidelity(
                           fixture_path(fixture_entry), output_path, fidelity_hash
                         ))
          else
            gates << Gates.gate_failed("output-produced", true, false,
                                       "worker produced no output artifact")
          end
        end
      end

      if raw["status"] == "ok" && expected_facts && !expected_facts.empty?
        expected = if spec["mutate_id"] || spec["operation"] == "mutate"
                     expected_facts.merge("id" => spec["mutate_id"] ||
                                                  fixture_entry&.dig("mutation", "id_attribute"))
                   else
                     expected_facts
                   end
        gates.concat(Gates.evaluate_facts(expected, facts))
      end

      meta.merge(
        "id" => spec["id"],
        "operation" => spec["operation"] || spec.dig("meta", "operation") ||
          spec["kind"],
        "status" => raw["status"] || "failed",
        "skip_reason" => raw["skip_reason"],
        "errors" => Array(raw["errors"]),
        "unsupported" => unsupported,
        "gates" => gates,
        "facts" => facts,
        "artifacts" => artifacts,
        "metrics" => normalize_metrics(spec, raw, meta),
        "validation_outcomes" => raw["validation_outcomes"],
      ).then { |c| mark_gate_failure(c) }
    end

    def mark_gate_failure(case_hash)
      failed = Array(case_hash["gates"]).any? { |g| !g["passed"] }
      case_hash["gate_failed"] = failed if case_hash["status"] == "ok"
      case_hash
    end

    def failed_case_for_spec(spec, meta, reason)
      mark_gate_failure(meta.merge(
        "id" => spec["id"],
        "operation" => spec["operation"] || spec["kind"],
        "status" => "failed",
        "errors" => [reason],
        "unsupported" => [],
        "gates" => [],
        "facts" => {},
        "artifacts" => {},
        "metrics" => {},
      ))
    end

    def suite_summary(cases)
      {
        "total" => cases.length,
        "ok" => cases.count { |c| c["status"] == "ok" },
        "failed" => cases.count { |c| c["status"] == "failed" },
        "skipped" => cases.count { |c| c["status"] == "skipped" },
        "unsupported" => cases.count { |c| c["status"] == "unsupported" },
        "gates_passed" => cases.sum { |c| Array(c["gates"]).count { |g| g["passed"] } },
        "gates_failed" => cases.sum { |c| Array(c["gates"]).count { |g| !g["passed"] } },
      }
    end

    def guarded_suite(id)
      yield
    rescue StandardError => e
      {
        "id" => id,
        "title" => Markdown::SUITE_TITLES[id] || id,
        "description" => "Suite failed to run: #{e.class}: #{e.message}",
        "error" => "#{e.class}: #{e.message}",
        "cases" => [],
        "summary" => suite_summary([]),
      }
    end

    # ------------------------------------------------------------ XML suite

    def run_xml_suite
      specs = []
      metas = {}
      ruby_lanes = []
      ruby_lanes << "lutaml-ruby-leptris" if available?("lutaml-ruby-leptris")
      ruby_lanes << "lutaml-ruby-nokogiri" if available?("lutaml-ruby-nokogiri")

      @manifest.fetch("xml").each do |fixture|
        next unless fixture["model"]

        fixture_path = fixture_path(fixture)
        %w[parse serialize roundtrip].each do |op|
          ruby_lanes.each do |lane|
            id = "xml/#{lane}/#{fixture['id']}/#{op}"
            specs << {
              "id" => id,
              "kind" => "xml",
              "model" => fixture["model"],
              "fixture_path" => fixture_path,
              "adapter" => LANE_META.fetch(lane)[:adapter],
              "operation" => op,
              "samples" => @options[:samples],
              "warmup" => @options[:warmup],
              "input_bytes" => File.size(fixture_path),
            }
            metas[id] = {
              spec: specs.last,
              meta: lane_meta(lane).merge(
                "suite" => "xml",
                "workload" => fixture["id"],
                "lane" => lane,
                "tool_family" => "lutaml",
                "measurement_class" => "model_binding",
              ),
              fixture: fixture,
            }
          end
        end
        if fixture["mutation"]
          ruby_lanes.each do |lane|
            id = "xml/#{lane}/#{fixture['id']}/mutate"
            specs << {
              "id" => id,
              "kind" => "xml",
              "model" => fixture["model"],
              "fixture_path" => fixture_path,
              "adapter" => LANE_META.fetch(lane)[:adapter],
              "operation" => "mutate",
              "mutate_id" => fixture.dig("mutation", "id_attribute"),
              "samples" => @options[:samples],
              "warmup" => @options[:warmup],
              "input_bytes" => File.size(fixture_path),
            }
            metas[id] = {
              spec: specs.last,
              meta: lane_meta(lane).merge(
                "suite" => "xml",
                "workload" => fixture["id"],
                "lane" => lane,
                "tool_family" => "lutaml",
                "measurement_class" => "model_binding",
              ),
              fixture: fixture,
            }
          end
        end

        raw_xml_engines.each do |engine|
          %w[raw_parse raw_serialize].each do |operation|
            op_label = operation == "raw_parse" ? "parse" : "serialize"
            lane = "raw-#{engine}"
            id = "xml/#{lane}/#{fixture['id']}/#{op_label}"
            specs << {
              "id" => id,
              "kind" => "raw_xml",
              "engine" => engine,
              "fixture_path" => fixture_path,
              "operation" => operation,
              "samples" => @options[:samples],
              "warmup" => @options[:warmup],
              "input_bytes" => File.size(fixture_path),
            }
            metas[id] = {
              spec: specs.last,
              meta: lane_meta(lane).merge(
                "suite" => "xml",
                "workload" => fixture["id"],
                "lane" => lane,
                "tool_family" => "baseline",
                "measurement_class" => operation == "raw_parse" ? "raw_parse" : "raw_emit",
              ),
              fixture: fixture,
              raw: true,
            }
          end
        end
      end

      cases = []
      unless specs.empty?
        ruby_result = invoke_worker("ruby", specs, { "job_id" => "xml-ruby" })
        by_id = cases_by_id(ruby_result)
        specs.each do |spec|
          info = metas.fetch(spec["id"])
          raw = by_id[spec["id"]]
          if raw.nil?
            cases << failed_case_for_spec(spec, info[:meta],
                                          "worker returned no result for case")
            next
          end
          if info[:raw]
            extra = []
            if spec["operation"] == "raw_parse"
              root = raw.dig("facts", "root_name").to_s
              extra << Gates.gate("raw-parse-root-present", !root.empty?, "root name", root)
            end
            cases << apply_gates(
              spec, raw, info[:meta],
              fixture_entry: info[:fixture],
              expected_facts: nil,
              fidelity: spec["operation"] == "raw_serialize",
              extra_gates: extra,
            )
          else
            cases << apply_gates(
              spec, raw, info[:meta],
              fixture_entry: info[:fixture],
              expected_facts: info[:fixture]["expected_facts"],
              fidelity: spec["operation"] != "parse",
            )
          end
        end
      end

      if available?("lutaml-python")
        cases.concat(run_python_lutaml_xml_cases)
      end

      if available?("polyxml")
        cases.concat(run_polyxml_cases)
      end

      {
        "id" => "xml",
        "title" => Markdown::SUITE_TITLES["xml"],
        "description" => "Parse, serialize, and parse-serialize round-trips over mixed-content " \
                         "and standards-style XML fixtures, including residue and exact-value " \
                         "fidelity gates. Mutate cases edit a mapped field and re-check residue.",
        "cases" => cases,
        "summary" => suite_summary(cases),
      }
    end

    # -------------------------------------------------------- formats suite

    def run_formats_suite
      entries = FormatFixtures.write(
        File.join(@scratch, "format-fixtures"),
        formats: %w[json yaml toml xml hash turtle],
        scales: %w[small medium]
      )
      specs = []
      metas = {}
      %w[json yaml toml hash].each do |fmt|
        %w[small medium].each do |scale|
          entry = entries.fetch("#{fmt}/#{scale}")
          lutaml_lanes = []
          lutaml_lanes << ["lutaml-ruby-kv-auto", "auto"] if available?("lutaml-ruby-kv-native")
          lutaml_lanes << ["lutaml-ruby-kv-ruby", "ruby"]
          lutaml_lanes.each do |lane, native_lane|
            %w[parse serialize roundtrip].each do |op|
              id = "formats/#{lane}/#{fmt}/#{scale}/#{op}"
              specs << {
                "id" => id, "kind" => "format", "lane_kind" => "lutaml",
                "format" => fmt, "scale" => scale, "lane" => lane,
                "native_lane" => native_lane, "operation" => op,
                "fixture_path" => entry["path"],
                "samples" => @options[:samples], "warmup" => @options[:warmup],
                "input_bytes" => entry["bytes"],
              }
              metas[id] = {
                spec: specs.last, entry: entry,
                meta: lane_meta(lane).merge(
                  "suite" => "formats", "workload" => "#{fmt}/#{scale}",
                  "lane" => lane, "tool_family" => "lutaml",
                  "measurement_class" => "model_binding",
                ),
              }
            end
          end
          Baselines.raw_kv_specs(fmt).each do |raw_spec|
            engine = raw_spec["engine"]
            lane = "raw-#{engine}"
            next unless available?(lane)

            %w[raw_parse raw_serialize].each do |operation|
              op_label = operation == "raw_parse" ? "parse" : "serialize"
              id = "formats/#{lane}/#{fmt}/#{scale}/#{op_label}"
              specs << {
                "id" => id, "kind" => "format", "lane_kind" => "raw",
                "engine" => engine, "format" => fmt, "scale" => scale,
                "operation" => operation,
                "fixture_path" => entry["path"],
                "samples" => @options[:samples], "warmup" => @options[:warmup],
                "input_bytes" => entry["bytes"],
              }
              metas[id] = {
                spec: specs.last, entry: entry, raw: true,
                meta: lane_meta(lane).merge(
                  "suite" => "formats", "workload" => "#{fmt}/#{scale}",
                  "lane" => lane, "tool_family" => "baseline",
                  "measurement_class" => operation == "raw_parse" ? "raw_parse" : "raw_emit",
                ),
              }
            end
          end
        end
      end

      %w[small medium].each do |scale|
        entry = entries.fetch("xml/#{scale}")
        [["lutaml-ruby-leptris", "leptris"], ["lutaml-ruby-nokogiri", "nokogiri"]].each do |lane, adapter|
          %w[parse serialize roundtrip].each do |op|
            id = "formats/#{lane}/xml/#{scale}/#{op}"
            specs << {
              "id" => id, "kind" => "format", "lane_kind" => "lutaml",
              "format" => "xml", "scale" => scale, "lane" => lane,
              "adapter" => adapter, "operation" => op,
              "fixture_path" => entry["path"],
              "samples" => @options[:samples], "warmup" => @options[:warmup],
              "input_bytes" => entry["bytes"],
            }
            metas[id] = {
              spec: specs.last, entry: entry,
              meta: lane_meta(lane).merge(
                "suite" => "formats", "workload" => "xml/#{scale}",
                "lane" => lane, "tool_family" => "lutaml",
                "measurement_class" => "model_binding",
              ),
            }
          end
        end
        raw_xml_engines.each do |engine|
          lane = "raw-#{engine}"
          %w[raw_parse raw_serialize].each do |operation|
            op_label = operation == "raw_parse" ? "parse" : "serialize"
            id = "formats/#{lane}/xml/#{scale}/#{op_label}"
            specs << {
              "id" => id, "kind" => "format", "lane_kind" => "raw",
              "engine" => engine, "format" => "xml", "scale" => scale,
              "operation" => operation,
              "fixture_path" => entry["path"],
              "samples" => @options[:samples], "warmup" => @options[:warmup],
              "input_bytes" => entry["bytes"],
            }
            metas[id] = {
              spec: specs.last, entry: entry, raw: true,
              meta: lane_meta(lane).merge(
                "suite" => "formats", "workload" => "xml/#{scale}",
                "lane" => lane, "tool_family" => "baseline",
                "measurement_class" => operation == "raw_parse" ? "raw_parse" : "raw_emit",
              ),
            }
          end
        end
      end

      %w[small medium].each do |scale|
        entry = entries.fetch("turtle/#{scale}")
        %w[parse serialize roundtrip].each do |op|
          id = "formats/lutaml-ruby-turtle/turtle/#{scale}/#{op}"
          specs << {
            "id" => id, "kind" => "format", "lane_kind" => "lutaml",
            "format" => "turtle", "scale" => scale,
            "lane" => "lutaml-ruby-turtle", "operation" => op,
            "fixture_path" => entry["path"],
            "samples" => @options[:samples], "warmup" => @options[:warmup],
            "input_bytes" => entry["bytes"],
          }
          metas[id] = {
            spec: specs.last, entry: entry,
            meta: lane_meta("lutaml-ruby-turtle").merge(
              "suite" => "formats", "workload" => "turtle/#{scale}",
              "lane" => "lutaml-ruby-turtle", "tool_family" => "lutaml",
              "measurement_class" => "model_binding",
            ),
          }
        end
        if available?("raw-rdf_turtle")
          lane = "raw-rdf_turtle"
          %w[raw_parse raw_serialize].each do |operation|
            op_label = operation == "raw_parse" ? "parse" : "serialize"
            id = "formats/#{lane}/turtle/#{scale}/#{op_label}"
            specs << {
              "id" => id, "kind" => "format", "lane_kind" => "raw",
              "engine" => "rdf_turtle", "format" => "turtle", "scale" => scale,
              "operation" => operation,
              "fixture_path" => entry["path"],
              "samples" => @options[:samples], "warmup" => @options[:warmup],
              "input_bytes" => entry["bytes"],
            }
            metas[id] = {
              spec: specs.last, entry: entry, raw: true,
              meta: lane_meta(lane).merge(
                "suite" => "formats", "workload" => "turtle/#{scale}",
                "lane" => lane, "tool_family" => "baseline",
                "measurement_class" => operation == "raw_parse" ? "raw_parse" : "raw_emit",
              ),
            }
          end
        end
      end

      cases = []
      unless specs.empty?
        worker_result = invoke_worker("ruby", specs, { "job_id" => "formats-ruby" })
        by_id = cases_by_id(worker_result)
        specs.each do |spec|
          info = metas.fetch(spec["id"])
          raw = by_id[spec["id"]]
          if raw.nil?
            cases << failed_case_for_spec(spec, info[:meta],
                                          "worker returned no result for case")
            next
          end
          entry = info[:entry]
          fmt = spec["format"]
          expected = if info[:raw]
                       fmt == "xml" || fmt == "turtle" ? entry["raw_facts"] : entry["expected_facts"]
                     else
                       entry["expected_facts"]
                     end
          extra = []
          output_path = raw.dig("artifacts", "output_path")
          if output_path && File.exist?(output_path)
            extra.concat(format_output_gates(spec, entry, output_path))
          end
          cases << apply_gates(
            spec, raw, info[:meta],
            fixture_entry: nil,
            expected_facts: expected,
            fidelity: false,
            extra_gates: extra,
          )
        end
      end

      {
        "id" => "formats",
        "title" => Markdown::SUITE_TITLES["formats"],
        "description" => "Raw parser/serializer baselines against LutaML model binding " \
                         "over generated JSON, YAML, TOML, Hash, clean XML, and Turtle " \
                         "fixtures (small and medium tiers). Raw rows parse or emit a " \
                         "wire document with the engine alone; model-binding rows add " \
                         "schema mapping, collections, and round-trip checks.",
        "cases" => cases,
        "summary" => suite_summary(cases),
      }
    end

    def format_output_gates(spec, entry, output_path)
      fmt = spec["format"]
      text = File.read(output_path, encoding: "UTF-8")
      case fmt
      when "json", "yaml", "toml"
        decoded = Baselines.independent_decode(fmt, text)
        actual = FormatFixtures.normalize_repository_data(decoded)
        expected = FormatFixtures.normalize_repository_data(
          FormatFixtures.repository_data(entry.fetch("scale"))
        )
        [Gates.gate("independent-output-equal", actual == expected,
                    "canonical repository data",
                    actual == expected ? "equal" : "differ")]
      when "turtle"
        graph = Baselines.independent_decode("turtle", text)
        facts = Baselines.turtle_graph_facts(graph)
        expected_facts = entry["raw_facts"]
        [Gates.gate("independent-turtle-graph", facts == expected_facts,
                    expected_facts, facts)]
      when "xml"
        Gates.evaluate_fidelity(entry.fetch("path"), output_path,
                                { "tree_equivalent" => true })
      else
        []
      end
    rescue StandardError => e
      [Gates.gate_failed("independent-output-decode", "decodable output",
                         "#{e.class}: #{e.message}")]
    end

    def run_python_lutaml_xml_cases
      lml = @manifest.fetch("lml")
      xml_path = fixture_path(lml, "model").sub(/\.lml\z/, ".lml.xml")
      return [] unless File.exist?(xml_path)

      spec = {
        "id" => "xml/lutaml-python/publication/xml_roundtrip",
        "kind" => "xml_roundtrip",
        "lml_path" => fixture_path(lml, "model"),
        "xml_path" => xml_path,
        "samples" => @options[:samples],
        "warmup" => @options[:warmup],
        "input_bytes" => File.size(xml_path),
      }
      result = invoke_worker("python_lutaml", [spec],
                            { "job_id" => "xml-python-lutaml" })
      raw = cases_by_id(result)[spec["id"]]
      meta = lane_meta("lutaml-python", result).merge(
        "suite" => "xml", "workload" => "publication_lml_xml", "lane" => "lutaml-python",
      )
      return [failed_case_for_spec(spec, meta, "worker returned no result")] if raw.nil?

      meta["tool_family"] = "lutaml"
      [apply_gates(spec, raw, meta, fixture_entry: nil,
                   expected_facts: lml["expected_facts"])]
    end

    def run_polyxml_cases
      fixture = xml_fixture_entry("polyxml_book")
      return [] unless fixture

      schema = {
        "name" => "Book",
        "fields" => [
          { "name" => "id", "xmlName" => "id", "kind" => "attribute", "scalarType" => "int" },
          { "name" => "title", "xmlName" => "title", "kind" => "element", "scalarType" => "string" },
          { "name" => "price", "xmlName" => "price", "kind" => "element", "scalarType" => "float" },
        ],
      }
      specs = [
        {
          "id" => "xml/polyxml/polyxml_book/parse",
          "kind" => "polyxml_roundtrip",
          "operation" => "roundtrip",
          "xml_path" => fixture_path(fixture),
          "schema" => schema,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
          "input_bytes" => File.size(fixture_path(fixture)),
        },
        {
          "id" => "xml/polyxml/complex_fixtures/unsupported_probe",
          "kind" => "polyxml_complex_probe",
          "operation" => "unsupported_probe",
          "samples" => 1,
          "warmup" => 0,
        },
      ]
      result = invoke_worker("node_polyxml", specs,
                            { "job_id" => "xml-polyxml" })
      by_id = cases_by_id(result)
      out = []
      specs.each do |spec|
        raw = by_id[spec["id"]]
        meta = lane_meta("polyxml", result).merge(
          "suite" => "xml",
          "workload" => spec["kind"] == "polyxml_roundtrip" ? "polyxml_book" : "complex_fixtures",
          "lane" => "polyxml",
          "tool_family" => "competitor",
        )
        if raw.nil?
          out << failed_case_for_spec(spec, meta, "worker returned no result")
          next
        end
        out << apply_gates(
          spec, raw, meta,
          fixture_entry: nil,
          expected_facts: spec["kind"] == "polyxml_roundtrip" ? fixture["expected_facts"] : nil,
        )
      end
      out
    end

    # ------------------------------------------------------- multilang suite

    def run_multilang_suite
      lml = @manifest.fetch("lml")
      lml_path = fixture_path(lml, "model")
      valid_path = fixture_path(lml, "valid")
      invalid_paths = lml.fetch("invalid").transform_values do |path|
        File.join(FIXTURES_DIR, path)
      end
      expected_facts = lml["expected_facts"]
      xml_path = File.join(FIXTURES_DIR, "lml/publication.lml.xml")

      cases = []
      cases.concat(run_startup_cases)

      bundle_path = nil
      ruby_specs = [
        {
          "id" => "multilang/lutaml-ruby-lml/compile",
          "kind" => "lml", "lml_kind" => "compile",
          "operation" => "compile", "lml_path" => lml_path,
        },
        {
          "id" => "multilang/lutaml-ruby-lml/generate_ruby",
          "kind" => "lml", "lml_kind" => "generate_ruby",
          "operation" => "generate", "lml_path" => lml_path,
        },
        {
          "id" => "multilang/lutaml-ruby-lml/parse_validate",
          "kind" => "lml", "lml_kind" => "parse_validate",
          "operation" => "parse_validate", "lml_path" => lml_path,
          "valid_path" => valid_path, "invalid_paths" => invalid_paths,
          "input_bytes" => File.size(valid_path),
        },
        {
          "id" => "multilang/lutaml-ruby-lml/export_bundle",
          "kind" => "lml", "lml_kind" => "export_bundle",
          "operation" => "generate_bundle", "lml_path" => lml_path,
        },
      ]
      ruby_specs.each do |spec|
        spec["samples"] = @options[:samples]
        spec["warmup"] = @options[:warmup]
      end
      ruby_result = invoke_worker("ruby", ruby_specs, { "job_id" => "multilang-ruby" })
      ruby_by_id = cases_by_id(ruby_result)
      ruby_specs.each do |spec|
        raw = ruby_by_id[spec["id"]]
        meta = lane_meta("lutaml-ruby-lml", ruby_result).merge(
          "suite" => "multilang",
          "workload" => "publication_lml",
          "lane" => "lutaml-ruby-lml",
          "tool_family" => "lutaml",
        )
        if raw.nil?
          cases << failed_case_for_spec(spec, meta, "worker returned no result")
          next
        end
        bundle_path = raw.dig("artifacts", "bundle_path") if spec["lml_kind"] == "export_bundle"
        cases << apply_gates(
          spec, raw, meta,
          fixture_entry: nil,
          expected_facts: spec["lml_kind"] == "parse_validate" ? expected_facts : nil,
        )
      end

      unless bundle_path && File.exist?(bundle_path)
        bundle_path = nil
      end

      if available?("lutaml-python")
        py_specs = [
          {
            "id" => "multilang/lutaml-python/generate",
            "kind" => "lml_generate", "operation" => "generate",
            "lml_path" => lml_path,
          },
          {
            "id" => "multilang/lutaml-python/parse_validate",
            "kind" => "json_parse_validate", "operation" => "parse_validate",
            "lml_path" => lml_path, "valid_path" => valid_path,
            "invalid_paths" => invalid_paths,
          },
          {
            "id" => "multilang/lutaml-python/json_roundtrip",
            "kind" => "json_roundtrip", "operation" => "json_roundtrip",
            "lml_path" => lml_path, "valid_path" => valid_path,
          },
          {
            "id" => "multilang/lutaml-python/xml_roundtrip",
            "kind" => "xml_roundtrip", "operation" => "roundtrip",
            "lml_path" => lml_path, "xml_path" => xml_path,
          },
        ]
        py_specs.each do |spec|
          spec["samples"] = @options[:samples]
          spec["warmup"] = @options[:warmup]
        end
        py_result = invoke_worker("python_lutaml", py_specs,
                                 { "job_id" => "multilang-python-lutaml" })
        by_id = cases_by_id(py_result)
        py_specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta("lutaml-python", py_result).merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => "lutaml-python", "tool_family" => "lutaml",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          cases << apply_gates(
            spec, raw, meta, fixture_entry: nil,
            expected_facts: %w[parse_validate json_roundtrip].include?(spec["operation"]) ||
                             spec["kind"] == "xml_roundtrip" ? expected_facts : nil,
          )
        end
      end

      if available?("lutaml-rust")
        rust_specs = [
          {
            "id" => "multilang/lutaml-rust/compile",
            "kind" => "compile", "operation" => "compile",
            "lml_path" => lml_path, "valid_path" => valid_path,
          },
          {
            "id" => "multilang/lutaml-rust/parse_validate",
            "kind" => "json_parse_validate", "operation" => "parse_validate",
            "lml_path" => lml_path, "valid_path" => valid_path,
            "invalid_paths" => invalid_paths,
          },
          {
            "id" => "multilang/lutaml-rust/json_roundtrip",
            "kind" => "json_roundtrip", "operation" => "json_roundtrip",
            "lml_path" => lml_path, "valid_path" => valid_path,
          },
          {
            "id" => "multilang/lutaml-rust/xml_roundtrip",
            "kind" => "xml_roundtrip", "operation" => "roundtrip",
            "lml_path" => lml_path, "valid_path" => valid_path,
            "xml_path" => xml_path,
          },
        ]
        rust_specs.each do |spec|
          spec["samples"] = @options[:samples]
          spec["warmup"] = @options[:warmup]
        end
        rust_result = invoke_worker("rust", rust_specs,
                                   { "job_id" => "multilang-rust" })
        by_id = cases_by_id(rust_result)
        rust_specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta("lutaml-rust", rust_result).merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => "lutaml-rust", "tool_family" => "lutaml",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          cases << apply_gates(
            spec, raw, meta, fixture_entry: nil,
            expected_facts: %w[parse_validate json_roundtrip].include?(spec["operation"]) ||
                             spec["kind"] == "xml_roundtrip" ? expected_facts : nil,
          )
        end
      end

      if available?("lutaml-typescript")
        ts_specs = []
        if bundle_path
          ts_specs << {
            "id" => "multilang/lutaml-typescript/validate_bundle",
            "kind" => "validate_bundle", "operation" => "validate_bundle",
            "bundle_path" => bundle_path,
          }
        end
        ts_specs << {
          "id" => "multilang/lutaml-typescript/instance_validation",
          "kind" => "instance_validation_probe",
          "operation" => "parse_validate",
        }
        ts_specs.each do |spec|
          spec["samples"] = @options[:samples]
          spec["warmup"] = @options[:warmup]
        end
        ts_result = invoke_worker("node_lutaml", ts_specs,
                                 { "job_id" => "multilang-node-lutaml" })
        by_id = cases_by_id(ts_result)
        ts_specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta("lutaml-typescript", ts_result).merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => "lutaml-typescript", "tool_family" => "lutaml",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          cases << apply_gates(spec, raw, meta, fixture_entry: nil,
                               expected_facts: nil)
        end
      end

      cases.concat(run_python_competitor_validation_cases(
                     lml, valid_path, invalid_paths, expected_facts
                   ))

      {
        "id" => "multilang",
        "title" => Markdown::SUITE_TITLES["multilang"],
        "description" => "One LML publication model compiled, generated, validated, and " \
                         "round-tripped across LutaML Ruby/Python/TypeScript/Rust lanes and " \
                         "Pydantic, msgspec, LinkML, and datamodel-code-generator.",
        "cases" => cases,
        "summary" => suite_summary(cases),
      }
    end

    def run_startup_cases
      cases = []
      if available?("lutaml-ruby-lml")
        result = invoke_worker("ruby", [], {
                                 "mode" => "startup",
                                 "require_lml" => true,
                                 "job_id" => "startup-ruby",
                               })
        cases << startup_case("lutaml-ruby-lml", result, "ruby")
      end
      if available?("lutaml-python")
        result = invoke_worker("python_lutaml", [], {
                                 "mode" => "startup", "job_id" => "startup-python-lutaml"
                               })
        cases << startup_case("lutaml-python", result, "python_lutaml")
      end
      if available?("lutaml-rust")
        result = invoke_worker("rust", [], {
                                 "mode" => "startup", "job_id" => "startup-rust"
                               })
        cases << startup_case("lutaml-rust", result, "rust")
      end
      if available?("lutaml-typescript")
        result = invoke_worker("node_lutaml", [], {
                                 "mode" => "startup", "job_id" => "startup-node-lutaml"
                               })
        cases << startup_case("lutaml-typescript", result, "node_lutaml")
      end
      %w[pydantic msgspec linkml xsdata datamodel_codegen].each do |tool|
        next unless available?(tool)

        result = invoke_worker("python_competitors", [], {
                                 "mode" => "startup", "tool" => tool,
                                 "job_id" => "startup-#{tool}",
                               })
        cases << startup_case(tool, result, "python_competitors")
      end
      cases
    end

    def startup_case(tool, result, worker)
      meta = lane_meta(tool, result).merge(
        "suite" => "multilang", "workload" => "startup", "lane" => tool,
        "operation" => "startup",
      )
      meta["tool_family"] ||= "competitor"
      wall = result["_process_wall_ms"]
      if result["worker_error"] || wall.nil?
        return mark_gate_failure(meta.merge(
          "id" => "multilang/startup/#{tool}",
          "status" => "failed",
          "errors" => [result["worker_error"] || "startup produced no result"],
          "unsupported" => [], "gates" => [], "facts" => {}, "artifacts" => {},
          "metrics" => {},
        ))
      end
      load_cpu = result["load_cpu_ms"]
      samples = [{ "wall_ms" => wall, "cpu_ms" => load_cpu, "allocs" => nil }]
      mark_gate_failure(meta.merge(
        "id" => "multilang/startup/#{tool}",
        "status" => "ok",
        "errors" => [],
        "unsupported" => [],
        "gates" => [Gates.gate_passed("startup-completed",
                                      expected: true, actual: true)],
        "facts" => {},
        "artifacts" => {},
        "metrics" => {
          "load_cpu_ms" => load_cpu,
          "process_wall_ms" => wall,
          "samples" => samples,
          "summary" => {
            "sample_count" => 1,
            "median_cpu_ms" => load_cpu,
            "median_wall_ms" => wall,
          },
        },
      ))
    end

    def run_python_competitor_validation_cases(lml, valid_path, invalid_paths,
                                               expected_facts)
      cases = []
      common_specs = [
        {
          "id" => "multilang/%<tool>s/parse_validate",
          "kind" => "json_parse_validate",
          "operation" => "parse_validate",
          "valid_path" => valid_path,
          "invalid_paths" => invalid_paths,
          "input_bytes" => File.size(valid_path),
        },
        {
          "id" => "multilang/%<tool>s/json_roundtrip",
          "kind" => "json_roundtrip",
          "operation" => "json_roundtrip",
          "valid_path" => valid_path,
          "input_bytes" => File.size(valid_path),
        },
      ]
      %w[pydantic msgspec].each do |tool|
        next unless available?(tool)

        specs = common_specs.map do |template|
          spec = JSON.parse(JSON.generate(template))
          spec["id"] = format(spec["id"], tool: tool)
          spec["samples"] = @options[:samples]
          spec["warmup"] = @options[:warmup]
          spec
        end
        result = invoke_worker("python_competitors", specs,
                               { "tool" => tool, "job_id" => "multilang-#{tool}" })
        by_id = cases_by_id(result)
        specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta(tool, result).merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => tool, "tool_family" => "competitor",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          cases << apply_gates(spec, raw, meta, fixture_entry: nil,
                               expected_facts: expected_facts)
        end
      end

      if available?("linkml")
        specs = [
          {
            "id" => "multilang/linkml/parse_validate",
            "kind" => "json_parse_validate",
            "operation" => "parse_validate",
            "schema_path" => File.join(FIXTURES_DIR, @manifest.dig("linkml", "schema")),
            "target_class" => @manifest.dig("linkml", "target_class"),
            "valid_path" => valid_path,
            "invalid_paths" => invalid_paths,
            "input_bytes" => File.size(valid_path),
            "samples" => @options[:samples],
            "warmup" => @options[:warmup],
          },
          {
            "id" => "multilang/linkml/generate_pydantic",
            "kind" => "generate_model",
            "operation" => "generate",
            "schema_path" => File.join(FIXTURES_DIR, @manifest.dig("linkml", "schema")),
            "samples" => @options[:samples],
            "warmup" => @options[:warmup],
          },
        ]
        result = invoke_worker("python_competitors", specs,
                               { "tool" => "linkml", "job_id" => "multilang-linkml" })
        by_id = cases_by_id(result)
        specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta("linkml", result).merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => "linkml", "tool_family" => "competitor",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          cases << apply_gates(
            spec, raw, meta, fixture_entry: nil,
            expected_facts: spec["kind"] == "json_parse_validate" ? expected_facts : nil,
          )
        end
      end

      if available?("datamodel_codegen")
        schema_path = File.join(FIXTURES_DIR, "json/publication.schema.json")
        if File.exist?(schema_path)
          specs = [{
            "id" => "multilang/datamodel_codegen/parse_validate",
            "kind" => "validate_from_schema",
            "operation" => "parse_validate",
            "schema_path" => schema_path,
            "schema_kind" => "json_schema",
            "model_class" => "Publication",
            "valid_path" => valid_path,
            "invalid_paths" => invalid_paths,
            "input_bytes" => File.size(valid_path),
            "samples" => @options[:samples],
            "warmup" => @options[:warmup],
          }]
          result = invoke_worker("python_competitors", specs,
                                 { "tool" => "datamodel_codegen",
                                   "job_id" => "multilang-datamodel" })
          by_id = cases_by_id(result)
          specs.each do |spec|
            raw = by_id[spec["id"]]
            meta = lane_meta("datamodel_codegen", result).merge(
              "suite" => "multilang", "workload" => "publication_lml",
              "lane" => "datamodel_codegen", "tool_family" => "competitor",
            )
            if raw.nil?
              cases << failed_case_for_spec(spec, meta, "worker returned no result")
              next
            end
            cases << apply_gates(spec, raw, meta, fixture_entry: nil,
                                 expected_facts: expected_facts)
          end
        else
          meta = lane_meta("datamodel_codegen").merge(
            "suite" => "multilang", "workload" => "publication_lml",
            "lane" => "datamodel_codegen", "tool_family" => "competitor",
            "operation" => "parse_validate",
          )
          cases << {
            "id" => "multilang/datamodel_codegen/parse_validate",
            "status" => "skipped",
            "skip_reason" => "fixtures/json/publication.schema.json is missing",
            "unsupported" => [], "gates" => [], "facts" => {}, "artifacts" => {},
            "metrics" => {}, "errors" => [],
          }.merge(meta)
          cases.last["operation"] = "parse_validate"
        end
      end
      cases
    end

    # ------------------------------------------------------- standards suite

    def run_standards_suite
      xsd = @manifest.fetch("xsd")
      supported = xsd.fetch("supported")
      roundtrip = xsd.fetch("roundtrip")
      unsupported = xsd.fetch("unsupported_constructs")
      decimal = xsd.fetch("decimal_limitation")
      lml = @manifest.fetch("lml")
      pub_instance_entry = xml_fixture_entry("publication_instance")

      ruby_specs = [
        {
          "id" => "standards/lutaml-ruby/xsd_import",
          "kind" => "standards", "standards_kind" => "xsd_import",
          "operation" => "xsd_import",
          "xsd_path" => File.join(FIXTURES_DIR, supported["schema"]),
          "instance_path" => File.join(FIXTURES_DIR, supported["instance"]),
          "root_class" => supported["expected_root"],
          "facts_kind" => "publication",
          "instance_root" => true,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        },
        {
          "id" => "standards/lutaml-ruby/xsd_roundtrip",
          "kind" => "standards", "standards_kind" => "xsd_import",
          "operation" => "xsd_roundtrip",
          "xsd_path" => File.join(FIXTURES_DIR, roundtrip["schema"]),
          "instance_path" => File.join(FIXTURES_DIR, roundtrip["instance"]),
          "root_class" => roundtrip["expected_root"],
          "facts_kind" => "roundtrip",
          "instance_root" => true,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        },
        {
          "id" => "standards/lutaml-ruby/xsd_unsupported_constructs",
          "kind" => "standards", "standards_kind" => "xsd_unsupported",
          "operation" => "xsd_unsupported",
          "xsd_path" => File.join(FIXTURES_DIR, unsupported["schema"]),
          "root_class" => unsupported["supported_root"],
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        },
        {
          "id" => "standards/lutaml-ruby/xsd_decimal_limitation",
          "kind" => "standards", "standards_kind" => "xsd_decimal_limitation",
          "operation" => "xsd_decimal_limitation",
          "xsd_path" => File.join(FIXTURES_DIR, decimal["schema"]),
          "instance_path" => File.join(FIXTURES_DIR, decimal["instance"]),
          "root_class" => supported["expected_root"],
          "expected_exact" => decimal["expected_exact"],
          "reason" => decimal["reason"],
          "samples" => 1, "warmup" => 0,
        },
        {
          "id" => "standards/lutaml-ruby/json_schema_lml",
          "kind" => "standards", "standards_kind" => "json_schema",
          "operation" => "generate",
          "schema_source" => "lml",
          "lml_path" => File.join(FIXTURES_DIR, lml["model"]),
          "schema_kind" => "json",
          "valid_path" => File.join(FIXTURES_DIR, lml["valid"]),
          "invalid_paths" => lml["invalid"].transform_values do |path|
            File.join(FIXTURES_DIR, path)
          end,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        },
        {
          "id" => "standards/lutaml-ruby/json_schema_model",
          "kind" => "standards", "standards_kind" => "json_schema",
          "operation" => "generate",
          "schema_source" => "ruby_model",
          "lml_path" => File.join(FIXTURES_DIR, lml["model"]),
          "schema_kind" => "json",
          "valid_path" => File.join(FIXTURES_DIR, lml["valid"]),
          "invalid_paths" => lml["invalid"].transform_values do |path|
            File.join(FIXTURES_DIR, path)
          end,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        },
        {
          "id" => "standards/lutaml-ruby/metaschema_datatypes",
          "kind" => "standards", "standards_kind" => "metaschema_datatypes",
          "operation" => "validate",
          "samples" => 1, "warmup" => 0,
        },
        {
          "id" => "standards/lutaml-ruby/json_schema_import",
          "kind" => "standards", "standards_kind" => "json_schema_import_probe",
          "operation" => "import",
          "samples" => 1, "warmup" => 0,
        },
      ]
      ruby_result = invoke_worker("ruby", ruby_specs,
                                  { "job_id" => "standards-ruby" })
      ruby_by_id = cases_by_id(ruby_result)
      cases = []
      ruby_specs.each do |spec|
        raw = ruby_by_id[spec["id"]]
        meta = lane_meta("lutaml-ruby-lml", ruby_result).merge(
          "suite" => "standards",
          "workload" => standards_workload(spec),
          "lane" => "lutaml-ruby-lml",
          "tool_family" => "lutaml",
        )
        if raw.nil?
          cases << failed_case_for_spec(spec, meta, "worker returned no result")
          next
        end
        extra_gates = []
        extra_unsupported = []
        expected = nil
        fixture_entry = nil
        case spec["standards_kind"]
        when "xsd_import"
          if spec["facts_kind"] == "roundtrip"
            expected = @manifest.dig("xsd", "roundtrip", "expected_facts")
            if raw.dig("artifacts", "regenerated_xsd_path")
              extra_gates.concat(xsd_roundtrip_gates(spec["xsd_path"],
                                                     raw.dig("artifacts", "regenerated_xsd_path")))
            else
              extra_gates << Gates.gate_failed("xsd-roundtrip-equivalent", "regenerated XSD",
                                               "no regenerated XSD produced")
            end
          else
            expected = pub_instance_entry["expected_facts"]
            if raw.dig("artifacts", "regenerated_xsd_path")
              extra_unsupported.concat(publication_regeneration_gap(spec["xsd_path"], raw))
            end
            extra_unsupported.concat(xsd_instance_qualification_gap(spec, raw))
          end
        when "xsd_unsupported"
          construct_gates, construct_unsupported =
            xsd_unsupported_accounting(unsupported, raw)
          extra_gates.concat(construct_gates)
          extra_unsupported.concat(construct_unsupported)
        when "xsd_decimal_limitation"
          # Explicitly known import limitation; status is unsupported in worker.
          expected = nil
        when "json_schema"
          if spec["schema_source"] == "ruby_model"
            extra_gates.concat(json_schema_committed_gates(raw))
          end
        end
        cases << apply_gates(
          spec, raw, meta,
          fixture_entry: fixture_entry,
          expected_facts: expected,
          extra_gates: extra_gates,
          extra_unsupported: extra_unsupported,
        )
      end

      cases.concat(run_python_standards_cases(supported, decimal, pub_instance_entry))

      {
        "id" => "standards",
        "title" => Markdown::SUITE_TITLES["standards"],
        "description" => "XSD to LML import and regeneration, unsupported-construct " \
                         "accounting, JSON Schema generation and validation, and NIST " \
                         "Metaschema datatype validation on LutaML; xsdata and " \
                         "datamodel-code-generator where executable.",
        "cases" => cases,
        "summary" => suite_summary(cases),
      }
    end

    def standards_workload(spec)
      case spec["standards_kind"]
      when "xsd_import"
        spec["facts_kind"] == "roundtrip" ? "roundtrip.xsd" : "publication.xsd"
      when "xsd_unsupported" then "publication-extensions.xsd"
      when "xsd_decimal_limitation" then "publication-decimal.xsd"
      when "json_schema"
        spec["schema_source"] == "ruby_model" ? "publication.schema.json" : "publication.lml schema"
      when "metaschema_datatypes" then "metaschema_datatypes"
      when "json_schema_import_probe" then "json_schema_import"
      else spec["standards_kind"]
      end
    end

    def xsd_roundtrip_gates(source_path, regenerated_path)
      source_doc, source_error = Gates.parse_xml(File.read(source_path, encoding: "UTF-8"))
      regenerated_doc, regen_error = Gates.parse_xml(File.read(regenerated_path, encoding: "UTF-8"))
      if source_error || regen_error
        return [Gates.gate_failed("xsd-roundtrip-equivalent", "valid XML",
                                  source_error || regen_error)]
      end
      equivalent = Gates.canonical_document(source_doc) ==
                   Gates.canonical_document(regenerated_doc)
      [Gates.gate("xsd-roundtrip-equivalent", equivalent,
                  "canonical tree equivalent",
                  equivalent ? "equivalent" : Gates.diff_summary(
                    Gates.canonical_document(source_doc),
                    Gates.canonical_document(regenerated_doc)
                  ))]
    end

    def xsd_unsupported_accounting(unsupported, raw)
      source_path = File.join(FIXTURES_DIR, unsupported["schema"])
      regenerated_path = raw.dig("artifacts", "regenerated_xsd_path")
      lml_path = raw.dig("artifacts", "lml_path")
      gates = []
      entries = []
      source_doc, source_error = Gates.parse_xml(File.read(source_path, encoding: "UTF-8"))
      regenerated_doc, regen_error = if regenerated_path && File.exist?(regenerated_path)
                                       Gates.parse_xml(File.read(regenerated_path, encoding: "UTF-8"))
                                     else
                                       [nil, "no regenerated XSD produced"]
                                     end
      if source_error || regen_error
        gates << Gates.gate_failed("unsupported-constructs-accounted", "valid XSDs",
                                   source_error || regen_error)
        return [gates, entries]
      end

      accounted_all = true
      unsupported["constructs"].each do |construct|
        source_count = source_doc.xpath(construct["xpath"]).length
        regenerated_count = regenerated_doc.xpath(construct["xpath"]).length
        accounted = source_count.positive? && regenerated_count.zero?
        accounted_all &&= accounted
        entries << {
          "feature" => "XSD #{construct['name']}",
          "status" => accounted ? "skipped_by_importer" : "unaccounted",
          "reason" => "Construct has no LML representation; the importer records and skips it.",
          "evidence" => "source occurrences=#{source_count}, regenerated occurrences=#{regenerated_count}",
        }
        gates << Gates.gate(
          "unsupported-construct:#{construct['name']}",
          accounted,
          { "source" => "> 0", "regenerated" => 0 },
          { "source" => source_count, "regenerated" => regenerated_count },
        )
      end

      supported_paths = {
        "element record" => "//*[local-name()='element' and @name='record']",
        "element name" => "//*[local-name()='element' and @name='name']",
        "element count" => "//*[local-name()='element' and @name='count']",
        "element tag" => "//*[local-name()='element' and @name='tag']",
        "attribute id" => "//*[local-name()='attribute' and @name='id']",
        "attribute note" => "//*[local-name()='attribute' and @name='note']",
      }
      details = supported_paths.to_h do |label, xpath|
        [label, regenerated_doc.xpath(xpath).length]
      end
      retained = details.values.all?(&:positive?)
      gates << Gates.gate("supported-subset-retained", retained,
                          supported_paths.keys.to_h { |k| [k, "> 0"] }, details)
      if lml_path && File.exist?(lml_path)
        lml_text = File.read(lml_path, encoding: "UTF-8")
        gates << Gates.gate("supported-class-emitted", lml_text.include?("class Record"),
                            "class Record", lml_text.include?("class Record"))
      else
        gates << Gates.gate_failed("supported-class-emitted", "class Record", "no LML artifact")
      end
      [gates, entries]
    end

    def publication_regeneration_gap(source_path, raw)
      regenerated_path = raw.dig("artifacts", "regenerated_xsd_path")
      return [] unless regenerated_path && File.exist?(regenerated_path)

      source_doc, source_error = Gates.parse_xml(File.read(source_path, encoding: "UTF-8"))
      regen_doc, regen_error = Gates.parse_xml(File.read(regenerated_path, encoding: "UTF-8"))
      if source_error || regen_error
        return [{
          "feature" => "XSD regeneration for named complex types",
          "status" => "unsupported",
          "reason" => "Could not parse source or regenerated XSD.",
          "evidence" => (source_error || regen_error).to_s,
        }]
      end
      return [] if Gates.canonical_document(source_doc) == Gates.canonical_document(regen_doc)

      placeholder = regen_doc.xpath("//*[local-name()='element' and @name='item']").length
      [{
        "feature" => "XSD regeneration for named complex types and nested model collections",
        "status" => "unsupported",
        "reason" => 'XsdSchema.generate emits an inline placeholder <xs:element name="item"> ' \
                    "for a collection of a model without an explicit type_name; LML imported " \
                    "from named-type XSD does not carry type_name.",
        "evidence" => "regenerated XSD differs from source; item placeholders=#{placeholder}",
      }]
    end

    def xsd_instance_qualification_gap(spec, raw)
      source_path = spec["instance_path"]
      output_path = raw.dig("artifacts", "instance_output_path")
      return [] unless source_path && output_path && File.exist?(source_path) &&
                       File.exist?(output_path)

      source_doc, source_error = Gates.parse_xml(File.read(source_path, encoding: "UTF-8"))
      output_doc, output_error = Gates.parse_xml(File.read(output_path, encoding: "UTF-8"))
      if source_error || output_error
        return [{
          "feature" => "XSD import namespace qualification (elementFormDefault)",
          "status" => "unsupported",
          "reason" => "Generated instance output could not be compared: " \
                      "#{source_error || output_error}",
          "evidence" => "parse failure",
        }]
      end
      return [] if Gates.canonical_document(source_doc) == Gates.canonical_document(output_doc)

      unqualified = output_doc.xpath("//*").count do |node|
        node.namespace.nil? || node.namespace.href.to_s.empty?
      end
      [{
        "feature" => "XSD import namespace qualification (elementFormDefault)",
        "status" => "unsupported",
        "reason" => "Lutaml::Lml.from_xsd does not carry elementFormDefault=\"qualified\" " \
                    "into the compiled LML namespace; emitted child elements are written " \
                    "with xmlns=\"\" and land in no namespace.",
        "evidence" => "generated instance tree differs from source; child elements with " \
                      "xmlns=\"\": #{unqualified}",
      }]
    end

    def json_schema_committed_gates(raw)
      path = raw.dig("artifacts", "schema_path")
      committed = File.join(FIXTURES_DIR, "json/publication.schema.json")
      return [] unless path && File.exist?(path)

      generated = JSONUtil.read(path)
      gates = [Gates.gate("json-schema-parsed", true, true, generated.class.name)]
      if File.exist?(committed)
        expected = JSONUtil.read(committed)
        gates << Gates.gate("committed-schema-match", generated == expected,
                            "fixtures/json/publication.schema.json", generated)
      else
        gates << Gates.gate("committed-schema-present", false,
                            "fixtures/json/publication.schema.json", "missing")
      end
      gates
    end

    def run_python_standards_cases(supported, decimal, pub_instance_entry)
      cases = []
      xsd_path = File.join(FIXTURES_DIR, supported["schema"])
      instance_path = File.join(FIXTURES_DIR, supported["instance"])
      decimal_instance = File.join(FIXTURES_DIR, decimal["instance"])

      if available?("xsdata")
        specs = [
          {
            "id" => "standards/xsdata/roundtrip",
            "kind" => "xsdata_roundtrip",
            "operation" => "roundtrip",
            "xsd_path" => xsd_path,
            "instance_path" => instance_path,
            "input_bytes" => File.size(instance_path),
            "package" => "benchgen",
            "samples" => @options[:samples],
            "warmup" => @options[:warmup],
          },
          {
            "id" => "standards/xsdata/decimal",
            "kind" => "xsdata_decimal",
            "operation" => "parse",
            "xsd_path" => xsd_path,
            "instance_path" => decimal_instance,
            "package" => "benchgen_decimal",
            "samples" => @options[:samples],
            "warmup" => @options[:warmup],
          },
        ]
        result = invoke_worker("python_competitors", specs,
                               { "tool" => "xsdata", "job_id" => "standards-xsdata" })
        by_id = cases_by_id(result)
        specs.each do |spec|
          raw = by_id[spec["id"]]
          meta = lane_meta("xsdata", result).merge(
            "suite" => "standards",
            "workload" => spec["kind"] == "xsdata_decimal" ? "publication-decimal.xsd" : "publication.xsd",
            "lane" => "xsdata", "tool_family" => "competitor",
          )
          if raw.nil?
            cases << failed_case_for_spec(spec, meta, "worker returned no result")
            next
          end
          if spec["kind"] == "xsdata_decimal"
            actual = raw.dig("facts", "first_price")
            extra = [Gates.gate("decimal-exact", actual == decimal["expected_exact"],
                                decimal["expected_exact"], actual)]
            cases << apply_gates(spec, raw, meta, fixture_entry: nil,
                                 expected_facts: nil, extra_gates: extra)
          else
            cases << apply_gates(
              spec, raw, meta,
              fixture_entry: pub_instance_entry,
              expected_facts: pub_instance_entry["expected_facts"],
            )
          end
        end
      end

      if available?("datamodel_codegen")
        specs = [{
          "id" => "standards/datamodel_codegen/xsd_generate",
          "kind" => "generate_model",
          "operation" => "generate",
          "schema_path" => xsd_path,
          "schema_kind" => "xsd",
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
        }]
        result = invoke_worker("python_competitors", specs,
                               { "tool" => "datamodel_codegen",
                                 "job_id" => "standards-datamodel" })
        raw = cases_by_id(result)[specs.first["id"]]
        meta = lane_meta("datamodel_codegen", result).merge(
          "suite" => "standards", "workload" => "publication.xsd",
          "lane" => "datamodel_codegen", "tool_family" => "competitor",
        )
        if raw.nil?
          cases << failed_case_for_spec(specs.first, meta, "worker returned no result")
        else
          cases << apply_gates(specs.first, raw, meta, fixture_entry: nil,
                               expected_facts: nil)
        end
      end

      cases.concat(capability_unsupported_cases)
      cases
    end

    def capability_unsupported_cases
      cases = []
      if available?("lutaml-python")
        spec = {
          "id" => "standards/lutaml-python/xsd_import_probe",
          "kind" => "capability_probe", "operation" => "xsd_import",
          "samples" => 1, "warmup" => 0,
        }
        result = invoke_worker("python_lutaml", [spec],
                               { "job_id" => "standards-python-lutaml-probe" })
        raw = cases_by_id(result)[spec["id"]]
        meta = lane_meta("lutaml-python", result).merge(
          "suite" => "standards", "workload" => "publication.xsd",
          "lane" => "lutaml-python", "tool_family" => "lutaml",
        )
        cases << if raw
                   apply_gates(spec, raw, meta, fixture_entry: nil, expected_facts: nil)
                 else
                   failed_case_for_spec(spec, meta, "worker returned no result")
                 end
      end
      if available?("lutaml-rust")
        spec = {
          "id" => "standards/lutaml-rust/xsd_import_probe",
          "kind" => "capability_probe", "operation" => "xsd_import",
          "samples" => 1, "warmup" => 0,
        }
        result = invoke_worker("rust", [spec],
                               { "job_id" => "standards-rust-probe" })
        raw = cases_by_id(result)[spec["id"]]
        meta = lane_meta("lutaml-rust", result).merge(
          "suite" => "standards", "workload" => "publication.xsd",
          "lane" => "lutaml-rust", "tool_family" => "lutaml",
        )
        cases << if raw
                   apply_gates(spec, raw, meta, fixture_entry: nil, expected_facts: nil)
                 else
                   failed_case_for_spec(spec, meta, "worker returned no result")
                 end
      end
      cases
    end

    # -------------------------------------------------------------- output

    def preserve_artifacts(suites)
      suites.each do |suite|
        Array(suite["cases"]).each do |c|
          artifacts = c["artifacts"]
          next unless artifacts.is_a?(Hash) && !artifacts.empty?

          dir = File.join(@options[:output_dir], "artifacts",
                          c["id"].gsub(%r{[^A-Za-z0-9_.-]+}, "_"))
          artifacts.keys.each do |key|
            source = artifacts[key]
            skip = c["suite"] == "xml" ||
                   key == "instance_output_path" ||
                   (c["suite"] == "standards" && key == "output_path")
            if skip
              artifacts.delete(key)
              next
            end
            next unless source.is_a?(String) && File.exist?(source) &&
                        File.expand_path(source).start_with?(File.expand_path(@scratch))

            FileUtils.mkdir_p(dir)
            target = File.join(dir, File.basename(source))
            FileUtils.cp(source, target)
            artifacts[key] = relative_or_absolute(target)
          end
        end
      end
    end

    def relative_or_absolute(path)
      expanded = File.expand_path(path)
      prefix = "#{REPO_ROOT}/"
      expanded.start_with?(prefix) ? expanded.delete_prefix(prefix) : expanded
    end

    def assemble_result(suites)
      all_cases = suites.flat_map { |suite| suite["cases"] }
      {
        "schema" => SCHEMA,
        "generated_at" => Time.now.utc.iso8601,
        "harness" => {
          "command" => command_line,
          "samples" => @options[:samples],
          "warmup" => @options[:warmup],
          "timeout_s" => @options[:timeout],
          "only" => @options[:only],
          "python" => @options[:python],
          "node" => @options[:node],
          "node_modules" => @options[:node_modules],
          "rust_worker" => @options[:rust_worker],
        },
        "environment" => @env,
        "fixtures" => @fixtures,
        "availability" => @availability,
        "loads" => Array(@loads),
        "external_workloads" => Array(@external_workloads),
        "suites" => suites,
        "totals" => {
          "cases" => all_cases.length,
          "ok" => all_cases.count { |c| c["status"] == "ok" },
          "failed" => all_cases.count { |c| c["status"] == "failed" },
          "skipped" => all_cases.count { |c| c["status"] == "skipped" },
          "unsupported" => all_cases.count { |c| c["status"] == "unsupported" },
          "gates_passed" => all_cases.sum { |c| Array(c["gates"]).count { |g| g["passed"] } },
          "gates_failed" => all_cases.sum { |c| Array(c["gates"]).count { |g| !g["passed"] } },
        },
        "outputs" => {
          "json" => relative_or_absolute(File.join(@options[:output_dir], "latest.json")),
          "markdown" => relative_or_absolute(File.join(@options[:output_dir], "latest.md")),
        },
      }
    end

    def command_line
      ["bundle exec ruby benchmark/competitive/run.rb", *(@options[:argv] || [])].join(" ")
    end

    def write_outputs(result)
      json_path = File.join(@options[:output_dir], "latest.json")
      md_path = File.join(@options[:output_dir], "latest.md")
      JSONUtil.write(json_path, result)
      File.write(md_path, Markdown.render(result))
    end

    def print_summary(result)
      return if @options[:quiet]

      puts "Competitive benchmark completed (#{result['totals']['cases']} cases)"
      puts "  ok=#{result['totals']['ok']} failed=#{result['totals']['failed']} " \
           "skipped=#{result['totals']['skipped']} unsupported=#{result['totals']['unsupported']} " \
           "gates=#{result['totals']['gates_passed']}/" \
           "#{result['totals']['gates_passed'] + result['totals']['gates_failed']}"
      puts "  JSON: #{result.dig('outputs', 'json')}"
      puts "  Markdown: #{result.dig('outputs', 'markdown')}"
      result["suites"].each do |suite|
        next unless suite["error"]

        puts "  SUITE ERROR #{suite['id']}: #{suite['error']}"
      end
      failures = result["suites"].flat_map { |suite| suite["cases"] || [] }.select do |c|
        c["tool_family"] == "lutaml" &&
          (c["status"] == "failed" ||
           (c["status"] == "ok" && c["gate_failed"]))
      end
      failures.each do |c|
        failed_gates = Array(c["gates"]).reject { |g| g["passed"] }.map { |g| g["name"] }
        puts "  LUTAML FAILURE #{c['id']}: status=#{c['status']} " \
             "gates_failed=#{failed_gates.join(',')} errors=#{Array(c['errors']).join('; ')[0, 300]}"
      end
    end

    def exit_code(result)
      cases = result["suites"].flat_map { |suite| suite["cases"] || [] }
      hard_failure = result["suites"].any? { |suite| suite["error"] } ||
                     cases.any? { |c| c["status"] == "failed" }
      lutaml_gate_failure = cases.any? do |c|
        c["tool_family"] == "lutaml" &&
          (c["status"] == "failed" || (c["status"] == "ok" && c["gate_failed"]))
      end
      ((@options[:strict] && lutaml_gate_failure) || hard_failure) ? 1 : 0
    end
  end
end
