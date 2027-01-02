# frozen_string_literal: true

# ISO 10303 (SMOL/SRL) external workload support for the competitive
# benchmark harness and SOTA targets.
#
# The owner targets from metanorma/mxg#133 (next-graph t2b) are:
#   * full ISO 10303 part41 staged build under 60 seconds wall time;
#   * full SRL (43 descriptors) build under 8 GB RSS.
#
# The build itself lives in the MXG worktree and the ISO 10303 data tree,
# which are external to this repository. This module probes those paths,
# ingests existing build reports/logs read-only, and can optionally wrap a
# live build with a process-tree RSS monitor. Missing fixtures never
# fabricate a number: they produce an unavailable entry carrying the exact
# command needed to obtain one.

require "json"
require "rbconfig"
require "tmpdir"
require_relative "harness"
require_relative "process_stats"

module CompetitiveBench
  module Iso10303
    DEFAULT_DATA_ROOT = "/private/tmp/mxg-iso10303-data/3-suma-iso-10303-srl-run1"
    DEFAULT_SOURCE_ROOT = File.expand_path(
      "~/src/wt/iso-10303-mn-main/documents/iso-10303-41"
    )
    DEFAULT_MXG_WORKTREE = "/tmp/nextgraph-img-wt"
    DEFAULT_PART41_LOG = "/tmp/srl-run1-logs/isolate-41.log"
    OWNER_PART41_WALL_FLOOR_S = 60.0
    OWNER_SRL_RSS_FLOOR_GB = 8.0

    module_function

    def paths(root: nil, env: ENV)
      data_root = root || env["ISO10303_SRL_ROOT"] || DEFAULT_DATA_ROOT
      mxg_worktree = env["MXG_WORKTREE"] || DEFAULT_MXG_WORKTREE
      source_root = env["ISO10303_PART41_SOURCE_ROOT"] || DEFAULT_SOURCE_ROOT
      part41_dir = File.join(data_root, "documents", "iso-10303-41")
      targets = File.join(data_root, "build", "targets", "parts", "iso-10303-41")
      default_log = if data_root == DEFAULT_DATA_ROOT
                      DEFAULT_PART41_LOG
                    else
                      File.join(data_root, "isolate-41.log")
                    end
      {
        "data_root" => data_root,
        "source_root" => source_root,
        "mxg_worktree" => mxg_worktree,
        "mxg_gemfile" => File.join(mxg_worktree, "Gemfile"),
        "mxg_executable" => File.join(mxg_worktree, "mxg"),
        "part41_descriptor" => File.join(part41_dir, "input.yml"),
        "part41_source_document" => File.join(source_root, "document.adoc"),
        "part41_report" => File.join(data_root, "build", "report-isolate-iso-10303-41.json"),
        "part41_log" => env["ISO10303_PART41_LOG"] || default_log,
        "part41_preprocessed" => File.join(targets, "preprocessed-document", "document.adoc"),
        "part41_semantic_xml" => File.join(targets, "part-html", "document.xml"),
        "part41_presentation_xml" =>
          File.join(targets, "part-html", "document.presentation.xml"),
        "part41_html" => File.join(targets, "part-html", "document.html"),
        "srl_descriptor" => File.join(data_root, "input.yml"),
        "srl_peak_json" => env["ISO10303_SRL_PEAK_JSON"] ||
          File.join(data_root, "build", "srl-peak.json"),
      }
    end

    def exact_command(kind, all_paths, workers: 1)
      base_env = "RELATON_USE_API=0 BUNDLE_GEMFILE=#{all_paths['mxg_gemfile']} " \
                 "BUNDLE_DISABLE_LOCAL_REVISION_CHECK=true"
      isolate = kind == "part41" ? " --staged-shard-isolate iso-10303-41" : ""
      "cd #{all_paths['data_root']} && #{base_env} bundle exec ./mxg build " \
        "input.yml --staged --staged-workers #{workers}#{isolate}"
    end

    def probe(all_paths = paths)
      part41 = part41_probe(all_paths)
      srl = srl_probe(all_paths)
      {
        "paths" => all_paths,
        "part41" => part41,
        "srl" => srl,
        "commands" => {
          "part41" => exact_command("part41", all_paths),
          "srl" => exact_command("srl", all_paths),
        },
      }
    end

    def part41_probe(all_paths)
      source = all_paths["part41_source_document"]
      descriptor = all_paths["part41_descriptor"]
      available = File.exist?(descriptor) && File.exist?(source)
      reason = unless available
                 "ISO 10303 part41 descriptor or source document not found " \
                   "(#{descriptor}, #{source}); set ISO10303_SRL_ROOT / " \
                   "ISO10303_PART41_SOURCE_ROOT or run the command"
               end
      {
        "descriptor" => descriptor,
        "descriptor_exists" => File.exist?(descriptor),
        "source_document" => source,
        "source_exists" => File.exist?(source),
        "report_exists" => File.exist?(all_paths["part41_report"]),
        "log_exists" => File.exist?(all_paths["part41_log"]),
        "artifacts" => artifact_sizes(all_paths),
        "status" => available ? "available" : "unavailable",
        "reason" => reason,
        "command" => exact_command("part41", all_paths),
      }
    end

    def srl_probe(all_paths)
      descriptor = all_paths["srl_descriptor"]
      exists = File.exist?(descriptor)
      members = exists ? File.read(descriptor, encoding: "UTF-8")
                          .scan(/kind:\s*metanorma:collection@1/).length : 0
      peak_exists = File.exist?(all_paths["srl_peak_json"])
      {
        "descriptor" => descriptor,
        "descriptor_exists" => exists,
        "descriptor_count" => members,
        "peak_json" => all_paths["srl_peak_json"],
        "peak_json_exists" => peak_exists,
        "status" => exists ? "available" : "unavailable",
        "reason" => unless exists
                      "ISO 10303 SRL descriptor not found at #{descriptor}; " \
                        "set ISO10303_SRL_ROOT or run the command"
                    end,
        "command" => exact_command("srl", all_paths),
      }
    end

    def artifact_sizes(all_paths)
      {
        "preprocessed_bytes" => size_or_nil(all_paths["part41_preprocessed"]),
        "preprocessed_lines" => line_count(all_paths["part41_preprocessed"]),
        "semantic_xml_bytes" => size_or_nil(all_paths["part41_semantic_xml"]),
        "presentation_xml_bytes" => size_or_nil(all_paths["part41_presentation_xml"]),
        "html_bytes" => size_or_nil(all_paths["part41_html"]),
      }
    end

    def size_or_nil(path)
      File.exist?(path) ? File.size(path) : nil
    end

    def line_count(path)
      return nil unless File.exist?(path)

      File.foreach(path).count
    rescue StandardError
      nil
    end

    # Measure both external workloads from existing artifacts (read-only).
    def measure(all_paths: paths, run_part41: false, run_srl: false,
                timeout: 1800, workers: 1, out_root: nil)
      entries = []
      entries << if run_part41
                   run_live_part41(all_paths, timeout: timeout, out_root: out_root)
                 else
                   part41_from_artifacts(all_paths)
                 end
      entries << if run_srl
                   run_live_srl(all_paths, timeout: timeout, workers: workers,
                                out_root: out_root)
                 else
                   srl_from_artifacts(all_paths)
                 end
      entries
    end

    def part41_from_artifacts(all_paths)
      report_path = all_paths["part41_report"]
      log_path = all_paths["part41_log"]
      report = File.exist?(report_path) ? JSONUtil.read(report_path) : nil
      log = File.exist?(log_path) ? parse_part41_log(File.read(log_path, encoding: "UTF-8")) : nil
      if report.nil? && log.nil?
        return unavailable_part41(
          all_paths,
          "no part41 build report or log at #{report_path} / #{log_path}; " \
          "run the command or pass --iso10303-run-part41",
        )
      end

      metrics = {}
      metrics.merge!(part41_log_metrics(log)) if log
      metrics.merge!(part41_report_metrics(report)) if report
      metrics["wall_s"] = log["real_s"] if log && log["real_s"]
      metrics["wall_s"] ||= metrics["report_wall_s"]
      if metrics["peak_rss_bytes"].nil? && report
        metrics["peak_rss_bytes"] = max_step_memory_bytes(report)
        metrics["peak_rss_gb"] = metrics["peak_rss_bytes"] && metrics["peak_rss_bytes"] / 1_000_000_000.0
        metrics["peak_rss_gib"] = metrics["peak_rss_bytes"] && metrics["peak_rss_bytes"] / 1_073_741_824.0
      end
      size_info = artifact_sizes(all_paths)
      metrics["preprocessed_bytes"] ||= size_info["preprocessed_bytes"]
      metrics["preprocessed_lines"] ||= size_info["preprocessed_lines"]
      metrics["semantic_xml_bytes"] ||= size_info["semantic_xml_bytes"]
      metrics["presentation_xml_bytes"] ||= size_info["presentation_xml_bytes"]
      metrics["html_bytes"] ||= size_info["html_bytes"]

      wall = metrics["wall_s"]
      peak = metrics["peak_rss_gb"]
      {
        "id" => "iso10303-part41",
        "status" => "ok",
        "metrics" => metrics,
        "checks" => [
          check("part41-wall-under-60s", wall, OWNER_PART41_WALL_FLOOR_S,
                unit: "s"),
          check("part41-peak-rss-under-8gb", peak, OWNER_SRL_RSS_FLOOR_GB,
                unit: "GB"),
        ],
        "source" => {
          "report" => File.exist?(report_path) ? report_path : nil,
          "report_mtime" => File.exist?(report_path) ? File.mtime(report_path).utc.iso8601 : nil,
          "log" => File.exist?(log_path) ? log_path : nil,
          "log_mtime" => File.exist?(log_path) ? File.mtime(log_path).utc.iso8601 : nil,
        },
        "command" => exact_command("part41", all_paths),
        "artifacts" => size_info,
      }
    rescue StandardError => e
      unavailable_part41(all_paths, "#{e.class}: #{e.message}")
    end

    def unavailable_part41(all_paths, reason)
      {
        "id" => "iso10303-part41",
        "status" => "unavailable",
        "reason" => reason,
        "metrics" => {},
        "checks" => [],
        "command" => exact_command("part41", all_paths),
        "artifacts" => artifact_sizes(all_paths),
      }
    end

    def parse_part41_log(text)
      time_match = text.scan(
        /(?:^|\n)\s*([\d.]+)\s+real\s+([\d.]+)\s+user\s+([\d.]+)\s+sys/
      ).last
      rss_match = text.match(/(?:^|\n)\s*(\d+)\s+maximum resident set size/)
      stages = Hash.new(0.0)
      main_stages = {}
      text.scan(/\[metanorma\] Info: Stage ([a-z\/]+) \(([^)]+)\): ([\d.]+)s/) do |name, source, secs|
        stages[name] += secs.to_f
        main_stages[name] = secs.to_f if source == "document.adoc"
      end
      compile_totals = text.scan(/\[metanorma\] Info: Compile total \(([^)]+)\): ([\d.]+)s/).to_h do |source, secs|
        [source, secs.to_f]
      end
      {
        "real_s" => time_match && time_match[0].to_f,
        "user_s" => time_match && time_match[1].to_f,
        "sys_s" => time_match && time_match[2].to_f,
        "max_rss_bytes" => rss_match && rss_match[1].to_i,
        "stage_totals_s" => stages,
        "main_stages_s" => main_stages,
        "compile_totals_s" => compile_totals,
      }
    end

    def part41_log_metrics(log)
      metrics = {}
      if log["real_s"]
        metrics["log_real_s"] = log["real_s"]
        metrics["log_user_s"] = log["user_s"]
        metrics["log_sys_s"] = log["sys_s"]
      end
      if log["max_rss_bytes"]
        metrics["peak_rss_bytes"] = log["max_rss_bytes"]
        metrics["peak_rss_gb"] = log["max_rss_bytes"] / 1_000_000_000.0
        metrics["peak_rss_gib"] = log["max_rss_bytes"] / 1_073_741_824.0
      end
      metrics["semantic_s"] = log.dig("main_stages_s", "semantic")
      metrics["presentation_s"] = log.dig("main_stages_s", "presentation")
      metrics["html_s"] = log.dig("main_stages_s", "html")
      metrics["xml_s"] = log.dig("main_stages_s", "xml")
      schema_compile = (log["compile_totals_s"] || {}).select { |source, _| source.start_with?("doc_") }
      metrics["schema_docs_compile_s"] =
        (schema_compile.values.sum.round(3) unless schema_compile.empty?)
      metrics
    end

    def part41_report_metrics(report)
      steps = Array(report["steps"])
      by_target = {}
      steps.each do |step|
        target = step["target"].to_s
        suffix = target.split("/").last
        by_target[suffix] ||= step
      end
      metrics = {
        "report_wall_s" => report["duration_ms"] && (report["duration_ms"] / 1000.0).round(3),
        "report_memory_kb" => report["memory_kb"],
      }
      {
        "parsed-document" => "parse_s",
        "attached-document" => "attach_s",
        "part-html" => "part_html_s",
        "schema-docs-html" => "schema_docs_html_s",
        "schema-docs-adoc" => "schema_docs_adoc_s",
        "preprocessed-document" => "preprocess_s",
        "schema-collection" => "schema_collection_s",
      }.each do |suffix, key|
        step = by_target[suffix]
        metrics[key] = step["duration_ms"] && (step["duration_ms"] / 1000.0).round(3) if step
      end
      if (part_html = by_target["part-html"])
        metrics["part_html_step_memory_kb"] = part_html["memory_kb"]
      end
      max_step = steps.max_by { |step| step["memory_kb"].to_i }
      if max_step
        metrics["max_step_memory_kb"] = max_step["memory_kb"]
        metrics["max_step_target"] = max_step["target"]
      end
      metrics
    end

    def max_step_memory_bytes(report)
      kb = Array(report["steps"]).map { |step| step["memory_kb"].to_i }.max
      kb && kb.positive? ? kb * 1024 : nil
    end

    def srl_from_artifacts(all_paths)
      peak_path = all_paths["srl_peak_json"]
      unless File.exist?(peak_path)
        return unavailable_srl(
          all_paths,
          "no full SRL measurement artifact at #{peak_path}; run the command " \
          "with --iso10303-run-srl (or provide ISO10303_SRL_PEAK_JSON with " \
          "wall_s and peak_rss_bytes/peak_rss_gb)",
        )
      end

      data = JSONUtil.read(peak_path)
      bytes = data["peak_rss_bytes"]
      gb = data["peak_rss_gb"] || (bytes && bytes / 1_000_000_000.0)
      wall = data["wall_s"]
      metrics = {
        "wall_s" => wall,
        "peak_rss_bytes" => bytes,
        "peak_rss_gb" => gb,
        "peak_rss_gib" => bytes && bytes / 1_073_741_824.0,
        "workers" => data["workers"],
        "worker_peak_rss_bytes" => data["worker_peak_rss_bytes"],
        "measured_at" => data["measured_at"],
      }.compact
      {
        "id" => "iso10303-srl",
        "status" => "ok",
        "metrics" => metrics,
        "checks" => [
          check("srl-peak-rss-under-8gb", gb, OWNER_SRL_RSS_FLOOR_GB, unit: "GB"),
        ],
        "source" => {
          "peak_json" => peak_path,
          "mtime" => File.mtime(peak_path).utc.iso8601,
        },
        "command" => exact_command("srl", all_paths, workers: data["workers"] || 1),
      }
    rescue StandardError => e
      unavailable_srl(all_paths, "#{e.class}: #{e.message}")
    end

    def unavailable_srl(all_paths, reason)
      {
        "id" => "iso10303-srl",
        "status" => "unavailable",
        "reason" => reason,
        "metrics" => {},
        "checks" => [],
        "command" => exact_command("srl", all_paths),
      }
    end

    def check(name, actual, ceiling, unit:)
      passed = actual.nil? ? false : actual.to_f <= ceiling.to_f
      {
        "name" => name,
        "passed" => passed,
        "expected" => "<= #{ceiling} #{unit}",
        "actual" => actual,
        "ceiling" => ceiling,
        "unit" => unit,
      }
    end

    # ------------------------------------------------------------ live runs

    def run_live_part41(all_paths, timeout: 1800, out_root: nil)
      root = out_root || Dir.mktmpdir("lutaml-iso10303-part41-")
      cmd = live_command("part41", all_paths, out_root: root, workers: 1)
      run = run_with_peak_rss(cmd, { "BUNDLE_GEMFILE" => all_paths["mxg_gemfile"] },
                              chdir: all_paths["data_root"], timeout: timeout)
      report_path = File.join(root, "build", "report-isolate-iso-10303-41.json")
      report = File.exist?(report_path) ? JSONUtil.read(report_path) : nil
      log_text = run["stderr"].to_s + run["stdout"].to_s
      log = parse_part41_log(log_text)
      metrics = {}
      metrics["wall_s"] = run["wall_s"]
      metrics["peak_rss_bytes"] = run["peak_rss_bytes"]
      metrics["peak_rss_gb"] = run["peak_rss_bytes"] / 1_000_000_000.0
      metrics["peak_rss_gib"] = run["peak_rss_bytes"] / 1_073_741_824.0
      metrics.merge!(part41_report_metrics(report)) if report
      log_metrics = part41_log_metrics(log)
      metrics.merge!(log_metrics)
      metrics["wall_s"] = run["wall_s"]
      metrics["peak_rss_bytes"] = run["peak_rss_bytes"]
      metrics["peak_rss_gb"] = run["peak_rss_bytes"] / 1_000_000_000.0
      metrics["peak_rss_gib"] = run["peak_rss_bytes"] / 1_073_741_824.0
      metrics["exitstatus"] = run["exitstatus"]
      metrics["timed_out"] = run["timed_out"]
      status = run["exitstatus"].to_i.zero? && !run["timed_out"] ? "ok" : "failed"
      entry = {
        "id" => "iso10303-part41",
        "status" => status,
        "metrics" => metrics,
        "checks" => [
          check("part41-wall-under-60s", metrics["wall_s"], OWNER_PART41_WALL_FLOOR_S,
                unit: "s"),
          check("part41-peak-rss-under-8gb", metrics["peak_rss_gb"], OWNER_SRL_RSS_FLOOR_GB,
                unit: "GB"),
        ],
        "source" => { "run_mode" => "live", "out_root" => root },
        "command" => exact_command("part41", all_paths),
      }
      entry["reason"] = run["stderr_tail"] if status != "ok"
      entry
    rescue StandardError => e
      unavailable_part41(all_paths, "#{e.class}: #{e.message}")
    end

    def run_live_srl(all_paths, timeout: 7200, workers: 1, out_root: nil)
      root = out_root || Dir.mktmpdir("lutaml-iso10303-srl-")
      cmd = live_command("srl", all_paths, out_root: root, workers: workers)
      run = run_with_peak_rss(cmd, { "BUNDLE_GEMFILE" => all_paths["mxg_gemfile"] },
                              chdir: all_paths["data_root"], timeout: timeout)
      bytes = run["peak_rss_bytes"].to_i
      metrics = {
        "wall_s" => run["wall_s"],
        "peak_rss_bytes" => bytes,
        "peak_rss_gb" => bytes / 1_000_000_000.0,
        "peak_rss_gib" => bytes / 1_073_741_824.0,
        "workers" => workers,
        "exitstatus" => run["exitstatus"],
        "timed_out" => run["timed_out"],
        "measured_at" => Time.now.utc.iso8601,
      }
      status = run["exitstatus"].to_i.zero? && !run["timed_out"] ? "ok" : "failed"
      result = {
        "id" => "iso10303-srl",
        "status" => status,
        "metrics" => metrics,
        "checks" => [
          check("srl-peak-rss-under-8gb", metrics["peak_rss_gb"], OWNER_SRL_RSS_FLOOR_GB,
                unit: "GB"),
        ],
        "source" => { "run_mode" => "live", "out_root" => root },
        "command" => exact_command("srl", all_paths, workers: workers),
      }
      result["reason"] = run["stderr_tail"] if status != "ok"
      result
    rescue StandardError => e
      unavailable_srl(all_paths, "#{e.class}: #{e.message}")
    end

    def live_command(kind, all_paths, out_root:, workers:)
      args = [
        "bundle", "exec", all_paths["mxg_executable"], "build",
        all_paths["srl_descriptor"], "--staged",
        "--staged-workers", workers.to_s, "--out-root", out_root,
      ]
      args += ["--staged-shard-isolate", "iso-10303-41"] if kind == "part41"
      args
    end

    # Run a command while sampling the process tree RSS. Returns wall time,
    # peak RSS across the child process group tree, exit status, and tails
    # of stdout/stderr. Never raises on a non-zero exit.
    def run_with_peak_rss(cmd, env, chdir:, timeout:, interval: 0.25)
      out = Tempfile.new("lutaml-iso10303-out")
      err = Tempfile.new("lutaml-iso10303-err")
      out.close
      err.close
      full_env = {
        "RELATON_USE_API" => "0",
        "BUNDLE_DISABLE_LOCAL_REVISION_CHECK" => "true",
      }.merge(env)
      started = ProcessStats.wall_time
      pid = Process.spawn(full_env, *cmd, out: out.path, err: err.path,
                                             chdir: chdir, pgroup: true)
      peak_kb = 0
      timed_out = false
      status = nil
      loop do
        rss = process_tree_rss_kb(pid)
        peak_kb = rss if rss && rss > peak_kb
        _, status = Process.waitpid2(pid, Process::WNOHANG)
        break if status
        if ProcessStats.wall_time - started > timeout
          timed_out = true
          terminate_group(pid)
          status = reap(pid)
          break
        end
        sleep interval
      end
      wall_s = ProcessStats.wall_time - started
      {
        "wall_s" => wall_s.round(3),
        "peak_rss_bytes" => peak_kb.positive? ? peak_kb * 1024 : nil,
        "exitstatus" => status&.exitstatus,
        "timed_out" => timed_out,
        "stdout" => File.read(out.path, encoding: "UTF-8", invalid: :replace,
                                          undef: :replace),
        "stderr" => File.read(err.path, encoding: "UTF-8", invalid: :replace,
                                          undef: :replace),
        "stderr_tail" => File.read(err.path, encoding: "UTF-8", invalid: :replace,
                                                              undef: :replace)
                              .to_s[-500..],
      }
    rescue StandardError => e
      {
        "wall_s" => (ProcessStats.wall_time - started).round(3),
        "peak_rss_bytes" => nil,
        "exitstatus" => nil,
        "timed_out" => false,
        "stderr_tail" => "#{e.class}: #{e.message}",
      }
    ensure
      out&.unlink
      err&.unlink
    end

    def process_tree_rss_kb(root_pid)
      out = IO.popen(["ps", "-axo", "pid=,ppid=,rss="], &:read)
      children = Hash.new { |hash, key| hash[key] = [] }
      rss = {}
      out.each_line do |line|
        pid, ppid, kb = line.split
        next unless pid && ppid && kb

        children[ppid.to_i] << pid.to_i
        rss[pid.to_i] = kb.to_i
      end
      total = 0
      stack = [root_pid]
      seen = {}
      until stack.empty?
        pid = stack.pop
        next if seen[pid]

        seen[pid] = true
        total += rss[pid].to_i
        children[pid].each { |child| stack << child }
      end
      total.positive? ? total : nil
    rescue StandardError
      nil
    end

    def terminate_group(pid)
      Process.kill("-TERM", pid)
      sleep 0.2
      Process.kill("-KILL", pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def reap(pid)
      Process.waitpid2(pid)[1]
    rescue Errno::ECHILD
      nil
    end
  end
end
