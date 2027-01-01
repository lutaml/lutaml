# frozen_string_literal: true

# Fresh-process library-load probes shared by the competitive harness and
# the phase profiler. Each probe spawns workers/phase_probe_child.rb in
# "load" mode so the measured process loads exactly the requested
# entrypoints and reports require CPU, loaded features, per-gem file
# counts, allocations, and RSS.

require "rbconfig"
require "tmpdir"
require_relative "harness"

module CompetitiveBench
  module LoadProbes
    LOAD_TARGETS = {
      "lutaml/model" => ["lutaml/model"],
      "lutaml/model + lutaml/lml" => ["lutaml/model", "lutaml/lml"],
      "lutaml/model + lutaml/turtle" => ["lutaml/model", "lutaml/turtle"],
      "json (stdlib)" => ["json"],
      "yaml (Psych)" => ["yaml"],
      "nokogiri" => ["nokogiri"],
      "leptris" => ["leptris"],
      "oj" => ["oj"],
      "yeptris" => ["yeptris"],
    }.freeze

    CHILD_WORKER = File.join(WORKERS_DIR, "phase_probe_child.rb")

    module_function

    def run(samples: 2, timeout: 180)
      LOAD_TARGETS.map do |label, requires|
        runs = Array.new(samples) do |index|
          probe_once(label, requires, index, timeout)
        end
        ok = runs.all? { |row| row["status"] == "ok" }
        if ok
          summarize(label, requires, runs)
        else
          {
            "target" => label, "requires" => requires, "status" => "failed",
            "samples" => runs,
            "error" => runs.find { |row| row["error"] }&.fetch("error", nil),
          }
        end
      end
    end

    def probe_once(label, requires, index, timeout)
      safe = label.gsub(/[^A-Za-z0-9_.-]+/, "_")
      result_path = File.join(Dir.tmpdir,
                              "lutaml-load-#{Process.pid}-#{safe.hash.abs}-#{index}.json")
      job_path = "#{result_path}.job"
      JSONUtil.write(job_path, {
                       "result_path" => result_path,
                       "mode" => "load",
                       "requires" => requires,
                     })
      res = Subprocess.run(
        [RbConfig.ruby, "-I", File.join(REPO_ROOT, "lib"), CHILD_WORKER, job_path],
        timeout: timeout,
      )
      parsed = File.exist?(result_path) ? JSONUtil.read(result_path) : nil
      File.delete(result_path) if File.exist?(result_path)
      File.delete(job_path) if File.exist?(job_path)
      if parsed.nil? || parsed["error"]
        {
          "status" => "failed",
          "error" => parsed&.fetch("error", nil) ||
            "child exited #{res.exitstatus.inspect}: #{res.stderr.to_s.strip[0, 300]}",
          "process_wall_ms" => res.wall_ms.round(3),
        }
      else
        parsed.merge("status" => "ok", "process_wall_ms" => res.wall_ms.round(3))
      end
    end

    def summarize(label, requires, runs)
      cpu = runs.map { |r| r["require_cpu_ms"] }
      wall = runs.map { |r| r["process_wall_ms"] }
      rss = runs.map { |r| r["peak_rss_kb"] }.compact
      features = runs.map { |r| r["features"] }.compact
      lutaml_files = runs.map { |r| r["lutaml_files"] }.compact
      allocs = runs.map { |r| r["require_allocs"] }.compact
      first = runs.find { |r| r["status"] == "ok" } || {}
      {
        "target" => label,
        "requires" => requires,
        "status" => "ok",
        "samples" => runs,
        "summary" => {
          "sample_count" => runs.length,
          "median_require_cpu_ms" => round3(Stats.median(cpu)),
          "min_require_cpu_ms" => round3(cpu.min),
          "median_process_wall_ms" => round3(Stats.median(wall)),
          "min_process_wall_ms" => round3(wall.min),
          "median_peak_rss_kb" => rss.empty? ? nil : Stats.median(rss).round,
          "median_features" => features.empty? ? nil : Stats.median(features).round,
          "median_lutaml_files" => lutaml_files.empty? ? nil : Stats.median(lutaml_files).round,
          "median_require_allocs" => allocs.empty? ? nil : Stats.median(allocs).round,
          "gem_files" => first["gem_files"],
        },
      }
    end

    def round3(value)
      value.nil? ? nil : value.to_f.round(3)
    end
  end
end
