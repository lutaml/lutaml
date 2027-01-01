# frozen_string_literal: true

# Markdown summary generated from the competitive benchmark result JSON.
# Every number in the summary is read from the JSON; nothing is hand-picked.

require_relative "harness"

module CompetitiveBench
  module Markdown
    module_function

    SUITE_TITLES = {
      "xml" => "XML round-trip fidelity and performance",
      "multilang" => "Multi-language model generation and validation",
      "standards" => "Standards import and generation",
      "formats" => "Format comparison: raw parsers vs model binding",
    }.freeze

    def render(result)
      lines = []
      lines << "# Competitive benchmark results"
      lines << ""
      lines.concat(header_lines(result))
      lines << ""
      lines << "## Method"
      lines << ""
      lines << "* Harness command: `#{result.dig('harness', 'command')}`"
      lines << "* Samples per measured operation: #{result.dig('harness', 'samples')} " \
               "(warmup #{result.dig('harness', 'warmup')}); per-sample values are kept in the raw JSON."
      lines << "* Timings are measured inside the worker process (CPU time and wall time); " \
               "startup rows are fresh processes measured by the parent."
      lines << "* Correctness and fidelity gates are evaluated independently by the harness from " \
               "the fixture manifest expectations; failed gates are listed in full below."
      lines << "* Unavailable tools are skipped and listed with their probe result; no competitor " \
               "numbers are estimated or inferred."
      lines << "* Measurement classes: `model_binding` rows hydrate/emit typed LutaML models; " \
               "`raw_parse`/`raw_emit` rows call a parser or serializer engine directly " \
               "without schema mapping or complement capture; `schema_generation` rows are " \
               "recorded in the standards suite. Raw baselines are engine floors, not " \
               "equivalent work, and are reported separately from model binding."
      lines << "* SOTA targets: `benchmark/competitive/targets.json` defines per-workload " \
               "floor/stretch targets. Deterministic targets use allocation counts, loaded " \
               "features, or per-unit allocations; ratio targets divide two lanes measured " \
               "in the same run. Missing lanes report `no_data`; nothing is estimated."
      lines << "* Host load: the harness records the 1-minute load average at start and end " \
               "and classifies the run as `quiet` (<= 0.5 per logical CPU) or `loaded`; a " \
               "loaded host is flagged in the header. Compare allocation counts and " \
               "same-run ratios first on a loaded host."
      lines << ""
      lines << "## Tool availability"
      lines << ""
      lines.concat(availability_table(result))
      lines << ""
      if Array(result["loads"]).any?
        lines.concat(load_table(result))
        lines << ""
      end
      if Array(result["external_workloads"]).any?
        lines.concat(external_section(result))
        lines << ""
      end
      (result["suites"] || []).each do |suite|
        lines.concat(render_suite(suite))
        lines << ""
      end
      lines.concat(targets_section(result))
      lines << ""
      lines.concat(gate_failures_section(result))
      lines << ""
      lines.concat(unsupported_section(result))
      lines << ""
      lines << "## Raw data and rerun"
      lines << ""
      lines << "* Raw JSON: `#{result.dig('outputs', 'json')}`"
      lines << "* Generated Markdown: `#{result.dig('outputs', 'markdown')}`"
      lines << "* Rerun from a clean checkout:"
      lines << ""
      lines << "```sh"
      lines << "bundle install"
      lines << "bundle exec ruby benchmark/competitive/run.rb --output-dir benchmark/competitive/results"
      lines << "```"
      lines << ""
      lines << "See `benchmark/competitive/README.adoc` for competitor setup and flags."
      lines << ""
      lines.join("\n")
    end

    def header_lines(result)
      env = result.fetch("environment", {})
      cpu = env["cpu"] || {}
      ruby = env["ruby"] || {}
      git = env["git"] || {}
      load_end = env["load_average_end"]
      load_status = env["load_status"] || {}
      native = env["ruby_native"] || {}
      lines = [
        "Generated: #{result['generated_at']}",
        "Commit: `#{git['commit']}` (#{git['branch']}#{git['tracked_changes'] ? ', dirty' : ''})",
        "Host: #{cpu['model']} (#{cpu['logical_count']} logical CPUs), #{env['os']}",
        "Load average: #{Array(env['load_average']).join(' ')} (1m 5m 15m, recorded at start)" \
        "#{load_end ? "; #{Array(load_end).join(' ')} at end" : ''}",
        "Host load status: **#{load_status['status'] || 'unknown'}** " \
        "(#{load_status['load_per_cpu']} per logical CPU; quiet threshold <= " \
        "#{load_status['quiet_threshold_per_cpu']} per CPU)",
        "Ruby: #{ruby['version']} (#{ruby['platform']}, YJIT=#{ruby['yjit']})",
        "LutaML library version: #{env.dig('lutaml', 'library_version')}",
        "Native extension probe: loaded=#{native['loaded']}, version=#{native['version']} " \
        "(kv_plan=#{native['kv_plan']}, xml_plan=#{native['xml_plan']})",
      ]
      if env["load_caveat"]
        lines << ""
        lines << "> **Host load caveat**: the 1-minute load average at start was " \
                 "#{Array(env['load_average']).join(' ')} on #{cpu['logical_count']} " \
                 "logical CPUs (#{load_status['load_per_cpu']} per CPU; quiet threshold " \
                 "#{load_status['quiet_threshold_per_cpu']}). Wall times and some CPU " \
                 "times include host contention; allocation counts and same-run ratios " \
                 "are the reliable signals. Re-run on a quiet host for precise timings."
      end
      lines
    end

    def availability_table(result)
      rows = ["| Tool / lane | Runtime | Status | Version | Probe or reason |",
              "| --- | --- | --- | --- | --- |"]
      (result["availability"] || []).each do |entry|
        rows << "| #{cell(entry['label'] || entry['tool'])} | #{cell(entry['runtime'])} | " \
                "#{cell(entry['status'])} | #{cell(entry['version'] || '-')} | " \
                "#{cell(entry['reason'] || entry['probe'] || '-')} |"
      end
      rows
    end

    def load_table(result)
      lines = ["## Library load and setup (fresh process)", ""]
      lines << "| Target | Requires | n | Require CPU median ms | Process wall median ms | " \
               "Features | LutaML files | Require allocs | Peak RSS MiB | Gem files | Status |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      Array(result["loads"]).each do |entry|
        s = entry["summary"] || {}
        gem_files = s["gem_files"] || {}
        gems = gem_files.first(5).map { |name, count| "#{name}=#{count}" }.join(", ")
        lines << "| #{cell(entry['target'])} | #{cell(Array(entry['requires']).join(', '))} | " \
                 "#{s['sample_count'] || '-'} | #{num(s['median_require_cpu_ms'])} | " \
                 "#{num(s['median_process_wall_ms'])} | #{int_or_dash(s['median_features'])} | " \
                 "#{int_or_dash(s['median_lutaml_files'])} | " \
                 "#{int_or_dash(s['median_require_allocs'])} | " \
                 "#{mib(s['median_peak_rss_kb'])} | #{cell(gems)} | #{entry['status']} |"
      end
      lines
    end

    def external_section(result)
      entries = Array(result["external_workloads"])
      lines = ["## ISO 10303 external workloads (MXG/SRL)", ""]
      lines << "External workloads run outside this repository (MXG worktree and " \
               "ISO 10303 data tree). Measurements are read from the MXG build " \
               "report/log or a live process-tree RSS-monitored run; missing " \
               "artifacts report `unavailable` with the exact command."
      lines << ""
      lines << "| Workload | Status | Wall s | Peak RSS GB | Checks | Details / command |"
      lines << "| --- | --- | --- | --- | --- | --- |"
      entries.each do |entry|
        metrics = entry["metrics"] || {}
        checks = Array(entry["checks"]).map do |check|
          state = check["passed"] ? "pass" : "fail"
          "#{check['name']}=#{state} (#{num(check['actual'])} <= #{num(check['ceiling'])})"
        end.join("; ")
        details = []
        if entry["status"] == "ok"
          steps = %w[parse_s attach_s part_html_s semantic_s presentation_s html_s
                     schema_docs_html_s schema_docs_compile_s preprocess_s]
                  .filter_map do |key|
                    next if metrics[key].nil?

                    "#{key}=#{num(metrics[key])}"
                  end
          details << steps.join(", ") unless steps.empty?
          bytes = %w[preprocessed_bytes semantic_xml_bytes presentation_xml_bytes
                     html_bytes].filter_map do |key|
            next if metrics[key].nil?

            "#{key}=#{metrics[key]}"
          end
          details << "bytes: #{bytes.join(', ')}" unless bytes.empty?
          source = entry["source"] || {}
          details << "source: #{source.map { |k, v| "#{k}=#{v}" }.join(', ')}" unless source.empty?
          if metrics["preprocessed_lines"]
            details << "preprocessed_lines=#{metrics['preprocessed_lines']}"
          end
        else
          details << "reason: #{entry['reason']}"
          details << "command: `#{entry['command']}`"
        end
        lines << "| #{cell(entry['id'])} | #{cell(entry['status'])} | " \
                 "#{num(metrics['wall_s'])} | #{num(metrics['peak_rss_gb'])} | " \
                 "#{cell(checks.empty? ? '-' : checks)} | #{cell(details.join('; '))} |"
      end
      lines
    end

    def render_suite(suite)
      lines = []
      lines << "## #{suite['title']}"
      lines << ""
      lines << suite["description"] if suite["description"]
      lines << ""
      lines << "Summary: #{suite.dig('summary', 'total')} cases, " \
               "#{suite.dig('summary', 'ok')} ok, #{suite.dig('summary', 'failed')} failed, " \
               "#{suite.dig('summary', 'unsupported')} unsupported, " \
               "#{suite.dig('summary', 'skipped')} skipped; " \
               "gates: #{suite.dig('summary', 'gates_passed')} passed, " \
               "#{suite.dig('summary', 'gates_failed')} failed."
      lines << ""
      case suite["id"]
      when "xml" then lines.concat(xml_table(suite))
      when "multilang" then lines.concat(multilang_tables(suite))
      when "standards" then lines.concat(standards_table(suite))
      when "formats" then lines.concat(formats_table(suite))
      else lines.concat(generic_table(suite))
      end
      lines
    end

    def xml_table(suite)
      rows = ["| Workload | Lane / tool | Class | Op | n | CPU median ms | CPU min ms | " \
              "Wall median ms | Allocs | Peak RSS MiB | MB/s | Gates | Status |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
      suite["cases"].each do |c|
        m = c["metrics"] || {}
        s = m["summary"] || {}
        rows << "| #{cell(c['workload'])} | #{cell(c['tool'])} | " \
                "#{cell(c['measurement_class'] || 'model_binding')} | #{cell(c['operation'])} | " \
                "#{s['sample_count'] || '-'} | #{num(s['median_cpu_ms'])} | #{num(s['min_cpu_ms'])} | " \
                "#{num(s['median_wall_ms'])} | #{int_or_dash(s['median_allocs'])} | " \
                "#{mib(m['peak_rss_kb'])} | #{num(s['throughput_mb_s'])} | #{gate_summary(c)} | " \
                "#{status_label(c)} |"
      end
      rows
    end

    def formats_table(suite)
      rows = ["| Workload | Lane / tool | Class | Op | n | CPU median ms | CPU min ms | " \
              "Wall median ms | Allocs | Peak RSS MiB | MB/s | Gates | Status |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
      suite["cases"].each do |c|
        m = c["metrics"] || {}
        s = m["summary"] || {}
        rows << "| #{cell(c['workload'])} | #{cell(c['tool'])} | " \
                "#{cell(c['measurement_class'] || 'model_binding')} | #{cell(c['operation'])} | " \
                "#{s['sample_count'] || '-'} | #{num(s['median_cpu_ms'])} | #{num(s['min_cpu_ms'])} | " \
                "#{num(s['median_wall_ms'])} | #{int_or_dash(s['median_allocs'])} | " \
                "#{mib(m['peak_rss_kb'])} | #{num(s['throughput_mb_s'])} | #{gate_summary(c)} | " \
                "#{status_label(c)} |"
      end
      rows
    end

    def targets_section(result)
      targets = result["targets"]
      return [] unless targets.is_a?(Hash) && targets["rows"].is_a?(Array)

      lines = ["## SOTA targets", ""]
      lines << "Targets from `benchmark/competitive/targets.json`; summary: " \
               "#{targets.dig('summary', 'total')} targets, " \
               "#{targets.dig('summary', 'stretch')} stretch, " \
               "#{targets.dig('summary', 'floor')} floor, " \
               "#{targets.dig('summary', 'below_floor')} below floor, " \
               "#{targets.dig('summary', 'no_data')} no data."
      lines << ""
      lines << targets["definitions"] if targets["definitions"]
      lines << ""
      lines << "| Target | Workload / metric | Actual | Floor | Stretch | Status | Basis |"
      lines << "| --- | --- | --- | --- | --- | --- | --- |"
      targets["rows"].each do |row|
        actual = row["actual"].nil? ? "-" : format_target_value(row)
        basis = row["reason"] && row["status"] == "no_data" ? "no_data: #{row['reason']}" : row["basis"]
        workload = row["case_id"] || row["load_target"] || row["external_workload"]
        lines << "| `#{row['id']}` | #{cell(workload)} / " \
                 "#{cell(row['metric'])}#{row['ratio'] ? ' (ratio)' : ''} | #{cell(actual)} | " \
                 "#{cell(format_target_bound(row, row['floor']))} | " \
                 "#{cell(format_target_bound(row, row['stretch']))} | #{cell(row['status'])} | " \
                 "#{cell(basis)} |"
      end
      lines
    end

    def format_target_value(row)
      suffix = row["unit"] ? " #{row['unit']}" : ""
      row["ratio"] ? "#{format_target_num(row['actual'])}x" : "#{format_target_num(row['actual'])}#{suffix}"
    end

    def format_target_bound(row, value)
      return "-" if value.nil?

      row["ratio"] ? "#{format_target_num(value)}x" : "#{format_target_num(value)}#{row['unit'] ? " #{row['unit']}" : ''}"
    end

    def format_target_num(value)
      return "-" if value.nil?

      format("%.3f", value.to_f).sub(/\.?0+\z/, "")
    end

    def multilang_tables(suite)
      lines = []
      startup_cases, other = suite["cases"].partition { |c| c["operation"] == "startup" }
      unless startup_cases.empty?
        lines << "### Startup (fresh process)"
        lines << ""
        lines << "| Lane / tool | Process wall ms | Import CPU ms | Peak RSS MiB | Status |"
        lines << "| --- | --- | --- | --- | --- |"
        startup_cases.each do |c|
          m = c["metrics"] || {}
          s = m["summary"] || {}
          lines << "| #{cell(c['tool'])} | #{num(s['median_wall_ms'] || m['process_wall_ms'])} | " \
                   "#{num(m['load_cpu_ms'])} | #{mib(m['peak_rss_kb'])} | #{status_label(c)} |"
        end
        lines << ""
      end
      lines << "### Model generation and validation"
      lines << ""
      lines << "| Workload | Lane / tool | Op | n | CPU median ms | Wall median ms | " \
               "Allocs | Peak RSS MiB | Gates | Status |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      other.each do |c|
        m = c["metrics"] || {}
        s = m["summary"] || {}
        phase_summaries = m["phase_summaries"]
        if s.empty? && phase_summaries && !phase_summaries.empty?
          phase_summaries.each do |phase, ps|
            lines << "| #{cell(c['workload'])} | #{cell(c['tool'])} | " \
                     "#{cell("#{c['operation']}:#{phase}")} | " \
                     "#{ps['sample_count'] || '-'} | #{num(ps['median_cpu_ms'])} | " \
                     "#{num(ps['median_wall_ms'])} | #{int_or_dash(ps['median_allocs'])} | " \
                     "#{mib(m['peak_rss_kb'])} | #{gate_summary(c)} | #{status_label(c)} |"
          end
        else
          lines << "| #{cell(c['workload'])} | #{cell(c['tool'])} | #{cell(c['operation'])} | " \
                   "#{s['sample_count'] || '-'} | #{num(s['median_cpu_ms'])} | " \
                   "#{num(s['median_wall_ms'])} | #{int_or_dash(s['median_allocs'])} | " \
                   "#{mib(m['peak_rss_kb'])} | #{gate_summary(c)} | #{status_label(c)} |"
        end
      end
      lines
    end

    def standards_table(suite)
      rows = ["| Workload | Lane / tool | Phase | n | CPU median ms | Wall median ms | " \
              "Allocs | Peak RSS MiB | Gates | Status |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
      suite["cases"].each do |c|
        m = c["metrics"] || {}
        phase_summaries = m["phase_summaries"]
        if phase_summaries && !phase_summaries.empty?
          phase_summaries.each do |phase, s|
            rows << "| #{cell(c['workload'])} | #{cell(c['tool'])} | #{cell(phase)} | " \
                    "#{s['sample_count'] || '-'} | #{num(s['median_cpu_ms'])} | " \
                    "#{num(s['median_wall_ms'])} | #{int_or_dash(s['median_allocs'])} | " \
                    "#{mib(m['peak_rss_kb'])} | #{gate_summary(c)} | #{status_label(c)} |"
          end
          if m["summary"].nil? && phase_summaries.empty?
            rows << generic_row(c)
          end
        else
          rows << generic_row(c)
        end
      end
      rows
    end

    def generic_row(c)
      m = c["metrics"] || {}
      s = m["summary"] || {}
      "| #{cell(c['workload'])} | #{cell(c['tool'])} | #{cell(c['operation'])} | " \
        "#{s['sample_count'] || '-'} | #{num(s['median_cpu_ms'])} | " \
        "#{num(s['median_wall_ms'])} | #{int_or_dash(s['median_allocs'])} | " \
        "#{mib(m['peak_rss_kb'])} | #{gate_summary(c)} | #{status_label(c)} |"
    end

    def generic_table(suite)
      rows = ["| Workload | Lane / tool | Op | n | CPU median ms | Wall median ms | " \
              "Allocs | Peak RSS MiB | Gates | Status |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
      suite["cases"].each { |c| rows << generic_row(c) }
      rows
    end

    def gate_failures_section(result)
      lines = ["## Correctness and fidelity gate failures", ""]
      failures = all_cases(result).flat_map do |c|
        (c["gates"] || []).reject { |g| g["passed"] }.map { |g| [c, g] }
      end
      if failures.empty?
        lines << "No gate failed."
        return lines
      end
      lines << "| Suite | Workload | Lane / tool | Gate | Expected | Actual |"
      lines << "| --- | --- | --- | --- | --- | --- |"
      failures.each do |c, g|
        lines << "| #{cell(c['suite'])} | #{cell(c['workload'])} | #{cell(c['tool'])} | " \
                 "#{cell(g['name'])} | #{cell(short(g['expected']))} | " \
                 "#{cell(short(g['actual']))} |"
      end
      lines
    end

    def unsupported_section(result)
      lines = ["## Unsupported cases and refusals", ""]
      entries = []
      (result["availability"] || []).each do |entry|
        next unless %w[unavailable not_applicable].include?(entry["status"])

        entries << {
          "scope" => "lane #{entry['label'] || entry['tool']}",
          "feature" => entry["label"] || entry["tool"],
          "status" => entry["status"],
          "reason" => entry["reason"],
          "evidence" => entry["probe"],
        }
      end
      all_cases(result).each do |c|
        (c["unsupported"] || []).each do |u|
          entries << {
            "scope" => "#{c['suite']}/#{c['workload']} (#{c['tool']})",
            "feature" => u["feature"],
            "status" => u["status"] || "unsupported",
            "reason" => u["reason"],
            "evidence" => u["evidence"],
          }
        end
        if c["status"] == "skipped" && c["skip_reason"]
          entries << {
            "scope" => "#{c['suite']}/#{c['workload']} (#{c['tool']})",
            "feature" => c["operation"],
            "status" => "skipped",
            "reason" => c["skip_reason"],
            "evidence" => nil,
          }
        end
      end
      if entries.empty?
        lines << "None."
        return lines
      end
      lines << "| Scope | Feature | Status | Reason | Evidence |"
      lines << "| --- | --- | --- | --- | --- |"
      entries.each do |e|
        lines << "| #{cell(e['scope'])} | #{cell(e['feature'])} | #{cell(e['status'])} | " \
                 "#{cell(e['reason'])} | #{cell(short(e['evidence']))} |"
      end
      lines
    end

    def all_cases(result)
      (result["suites"] || []).flat_map { |suite| suite["cases"] || [] }
    end

    def gate_summary(c)
      gates = c["gates"] || []
      return "-" if gates.empty?

      passed = gates.count { |g| g["passed"] }
      "#{passed}/#{gates.length}"
    end

    def status_label(c)
      status = c["status"] || "unknown"
      if status != "ok" && c["skip_reason"]
        "#{status}: #{short(c['skip_reason'])}"
      else
        status
      end
    end

    def cell(value)
      text = value.to_s.gsub("|", "\\|").gsub("\n", " ")
      text.length > 180 ? "#{text[0, 177]}..." : text
    end

    def short(value)
      return "-" if value.nil?

      text = value.is_a?(String) ? value : JSON.generate(value)
      text = text.gsub("|", "\\|").gsub("\n", " ")
      text.length > 140 ? "#{text[0, 137]}..." : text
    end

    def num(value)
      return "-" if value.nil?

      format("%.3f", value.to_f)
    end

    def int_or_dash(value)
      value.nil? ? "-" : value.to_i.to_s
    end

    def mib(kb)
      return "-" if kb.nil?

      format("%.1f", kb.to_f / 1024.0)
    end
  end
end
