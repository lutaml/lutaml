# frozen_string_literal: true

# Markdown report generated from the phase-profile result JSON. Every
# number is read from the JSON; nothing is hand-picked.

require_relative "harness"
require_relative "process_stats"

module CompetitiveBench
  module PhaseReport
    module_function

    def render(result)
      lines = []
      lines << "# LutaML phase-level performance profile"
      lines << ""
      lines.concat(header_lines(result))
      lines << ""
      lines.concat(load_caveat(result))
      lines << ""
      lines << "## Method"
      lines << ""
      lines.concat(method_lines(result))
      lines << ""
      loads = result["loads"] || []
      unless loads.empty?
        lines.concat(load_table(loads))
        lines << ""
      end
      lines.concat(fresh_table(result))
      lines << ""
      lines.concat(end_to_end_summary(result))
      lines << ""
      lines << "## Workload phases"
      lines << ""
      (result["workloads"] || []).each do |workload|
        lines.concat(workload_section(workload))
        lines << ""
      end
      lines.concat(evidence_section(result))
      lines << ""
      lines << "## Raw data and rerun"
      lines << ""
      lines << "* Raw JSON: `#{result.dig('outputs', 'json')}`"
      lines << "* Generated Markdown: `#{result.dig('outputs', 'markdown')}`"
      lines << "* Command: `#{result['command']}`"
      lines << ""
      lines << "```sh"
      lines << "bundle exec ruby benchmark/competitive/profile_phases.rb \\"
      lines << "  --output-dir benchmark/competitive/results"
      lines << "```"
      lines << ""
      lines.join("\n")
    end

    def header_lines(result)
      env = result.fetch("environment", {})
      cpu = env["cpu"] || {}
      ruby = env["ruby"] || {}
      git = env["git"] || {}
      native = env["native"] || {}
      load_start = Array(env.dig("load_average", "start"))
      load_end = Array(env.dig("load_average", "end"))
      status = env["load_status"] || {}
      [
        "Generated: #{result['generated_at']}",
        "Commit: `#{git['commit']}` (#{git['branch']}#{git['tracked_changes'] ? ', dirty' : ''})",
        "Host: #{cpu['model']} (#{cpu['logical_count']} logical CPUs), #{env['os']}",
        "Load average: #{load_start.join(' ')} at start; #{load_end.join(' ')} at end (1m 5m 15m)",
        "Host load status: **#{status['status']}** " \
        "(#{status['load_per_cpu']} per logical CPU; quiet threshold <= " \
        "#{status['quiet_threshold_per_cpu']} per CPU)",
        "Ruby: #{ruby['version']} (#{ruby['platform']}, YJIT=#{ruby['yjit']})",
        "LutaML library version: #{env['library_version']}",
        "Native extension: loaded=#{native['loaded']}, version=#{native['version']} " \
        "(kv_plan=#{native['kv_plan']}, xml_plan=#{native['xml_plan']})",
        "Command: `#{result['command']}`",
        "Samples per phase: #{result.dig('settings', 'samples')} " \
        "(warmup #{result.dig('settings', 'warmup')}; large tiers " \
        "#{result.dig('settings', 'slow') ? 'included' : 'excluded'}); " \
        "evidence: #{result.dig('settings', 'evidence') ? 'collected (untimed)' : 'off'}",
      ]
    end

    def load_caveat(result)
      env = result.fetch("environment", {})
      unless env["load_caveat"]
        return ["Host load is within the quiet threshold; absolute timings on this " \
                "host are still single-run samples — compare within the run or repeat it."]
      end

      load = Array(env.dig("load_average", "start")).join(" ")
      [
        "> **Host load caveat**: the 1-minute load average at start was #{load} " \
        "on #{env.dig('cpu', 'logical_count')} logical CPUs " \
        "(#{env.dig('load_status', 'load_per_cpu')} per CPU; quiet threshold " \
        "#{env.dig('load_status', 'quiet_threshold_per_cpu')}). Wall times and " \
        "some CPU times include host contention. Allocation counts, object " \
        "counts, and phase ratios within this run are the reliable signals; " \
        "treat absolute milliseconds as directional evidence and re-run on a " \
        "quiet host for precise timings.",
      ]
    end

    def method_lines(result)
      settings = result["settings"] || {}
      [
        "* Each phase runs `warmup` untimed iterations followed by `samples` " \
        "measured iterations. A measured iteration starts with `GC.start`, " \
        "disables GC, then records process CPU time " \
        "(`CLOCK_PROCESS_CPUTIME_ID`), wall time (`CLOCK_MONOTONIC`), and Ruby " \
        "`total_allocated_objects` / `heap_live_slots` deltas around the " \
        "operation. Tables show the median; all samples are in the raw JSON.",
        "* `end_to_end_*` rows call the public LutaML API (`from_<format>`, " \
        "`to_<format>`, `from_xml`/`to_xml`, `from_turtle`/`to_turtle`, " \
        "`Lutaml::Lml.compile`) under the workload's configured lane.",
        "* `component` rows isolate a step of the pipeline (adapter parse, " \
        "model hydration, model walk, adapter serialization, complement scan, " \
        "descriptor walk, plan hydration, PlanSerializer) so the cost of each " \
        "step is visible. Components are measured with identical inputs and " \
        "may not sum exactly to the end-to-end operation.",
        "* `plan_compile` rows measure cold plan compilation (`invalidate` / " \
        "`clear_cached_plans!` before each sample) or warm plan cache hits. " \
        "`native_*` rows call the bundled native extension seam directly; a " \
        "`handled=false` fact means the seam refuses the input and the Ruby " \
        "lane owns it.",
        "* `raw_baseline` rows call the parser/serializer engine directly " \
        "(leptris, Nokogiri, RDF::Turtle) without model binding or complement " \
        "capture; they bound what the engine alone costs.",
        "* `fresh_process` rows run each workload in a new Ruby process: " \
        "library require, model file load, fixture read, first-use parse and " \
        "emit (including lazy plan compilation and autoloads), and warm " \
        "parse/emit. Parent-observed process wall time includes Ruby boot.",
        "* Evidence (allocation sites via `ObjectSpace` allocation tracing, " \
        "method calls via `TracePoint`) runs untimed on a separate invocation " \
        "after warmup; it identifies source locations and call counts and is " \
        "never used for timing. Evidence is skipped for `large` tiers unless " \
        "`--evidence-large` is passed.",
        "* Host load: `quiet` requires the 1-minute load average per logical " \
        "CPU to be at most 0.5 (#{settings['samples']} samples per phase after " \
        "#{settings['warmup']} warmup). A loaded host is reported in the header " \
        "and caveat above rather than hidden.",
      ]
    end

    def load_table(loads)
      lines = ["## Library load and setup (fresh process)", ""]
      lines << "| Target | Requires | n | Require CPU median ms | Require CPU min ms | " \
               "Process wall median ms | Features loaded | LutaML files | Require allocs | " \
               "Peak RSS MiB | Status |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      loads.each do |entry|
        s = entry["summary"] || {}
        lines << "| #{cell(entry['target'])} | #{cell(Array(entry['requires']).join(', '))} | " \
                 "#{s['sample_count'] || entry.dig('samples', 'length') || '-'} | " \
                 "#{num(s['median_require_cpu_ms'])} | #{num(s['min_require_cpu_ms'])} | " \
                 "#{num(s['median_process_wall_ms'])} | " \
                 "#{int_or_dash(s['median_features'])} | " \
                 "#{int_or_dash(s['median_lutaml_files'])} | " \
                 "#{int_or_dash(s['median_require_allocs'])} | " \
                 "#{mib(s['median_peak_rss_kb'])} | #{entry['status']} |"
      end
      gem_rows = loads.filter_map do |entry|
        next unless entry["status"] == "ok"

        gem_files = entry.dig("summary", "gem_files")
        next if gem_files.nil? || gem_files.empty?

        top = gem_files.first(8).map { |name, count| "#{name}=#{count}" }.join(", ")
        "| #{cell(entry['target'])} | #{cell(top)} |"
      end
      unless gem_rows.empty?
        lines << ""
        lines << "Gem files loaded (first sample, file counts per gem):"
        lines << ""
        lines << "| Target | Gem files |"
        lines << "| --- | --- |"
        lines.concat(gem_rows)
      end
      lines
    end

    def fresh_table(result)
      rows = []
      (result["workloads"] || []).each do |workload|
        fresh = workload["fresh_process"]
        next unless fresh
        rows << [workload, fresh]
      end
      if rows.empty?
        return ["## Fresh-process first use", "", "No fresh-process probes were run."]
      end

      lines = ["## Fresh-process first use", ""]
      lines << "| Workload | Require CPU ms | Model+fixture CPU ms | First compile CPU ms | " \
               "Warm compile CPU ms | First parse CPU ms | First parse allocs | " \
               "Warm parse CPU ms | Warm parse allocs | First emit CPU ms | " \
               "First emit allocs | Warm emit CPU ms | Warm emit allocs | " \
               "Process wall ms | Peak RSS MiB | Facts |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      rows.each do |workload, fresh|
        if fresh["error"]
          lines << "| #{cell(workload['id'])} | - | - | - | - | - | - | - | - | - | - | - | - | " \
                   "#{num(fresh['process_wall_ms'])} | - | ERROR: #{cell(fresh['error'])} |"
          next
        end
        setup = fresh["setup"] || {}
        timings = fresh["timings"] || {}
        setup_cpu = (setup["model_load_cpu_ms"].to_f + setup["fixture_read_cpu_ms"].to_f)
        first_parse = timings["first_parse"] || {}
        warm_parse = timings["warm_parse"] || {}
        first_emit = timings["first_emit"] || {}
        warm_emit = timings["warm_emit"] || {}
        compile_row = timings["first_compile"]
        warm_compile = timings["warm_compile"]
        facts = fresh["facts_match"]
        facts_label = facts.nil? ? "-" : (facts ? "ok" : "MISMATCH")
        lines << "| #{cell(workload['id'])} | #{num(setup['require_cpu_ms'])} | " \
                 "#{num(setup_cpu)} | #{compile_row ? num(compile_row['cpu_ms']) : '-'} | " \
                 "#{warm_compile ? num(warm_compile['cpu_ms']) : '-'} | " \
                 "#{num(first_parse['cpu_ms'])} | #{int_or_dash(first_parse['allocs'])} | " \
                 "#{num(warm_parse['cpu_ms'])} | #{int_or_dash(warm_parse['allocs'])} | " \
                 "#{num(first_emit['cpu_ms'])} | #{int_or_dash(first_emit['allocs'])} | " \
                 "#{num(warm_emit['cpu_ms'])} | #{int_or_dash(warm_emit['allocs'])} | " \
                 "#{num(fresh['process_wall_ms'])} | #{mib(fresh['peak_rss_kb'])} | " \
                 "#{facts_label} |"
      end
      lines
    end

    def end_to_end_summary(result)
      lines = ["## End-to-end summary", ""]
      lines << "| Workload | Family | Tier | Lane | Bytes | Parse CPU ms | Parse allocs | " \
               "Parse wall ms | Emit CPU ms | Emit allocs | Emit wall ms | Verification |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      (result["workloads"] || []).each do |workload|
        if workload["error"]
          lines << "| #{cell(workload['id'])} | #{cell(workload['family'])} | " \
                   "#{cell(workload['tier'])} | #{cell(workload['lane'])} | " \
                   "#{int_or_dash(workload.dig('fixture', 'bytes'))} | - | - | - | - | - | - | " \
                   "ERROR: #{cell(workload['error'])} |"
          next
        end
        phases = workload["phases"] || {}
        parse_phase = phases["end_to_end_parse"] || phases["end_to_end_from_xml"] ||
          phases["end_to_end_from_turtle"] || phases["end_to_end_compile"] ||
          phases["end_to_end_parse_validate"]
        emit_phase = phases["end_to_end_emit"] || phases["end_to_end_to_xml"] ||
          phases["end_to_end_to_turtle"] || phases["end_to_end_compile"]
        parse_s = parse_phase&.dig("summary") || {}
        emit_s = emit_phase&.dig("summary") || {}
        lines << "| #{cell(workload['id'])} | #{cell(workload['family'])} | " \
                 "#{cell(workload['tier'])} | #{cell(workload['lane'])} | " \
                 "#{int_or_dash(workload.dig('fixture', 'bytes'))} | " \
                 "#{num(parse_s['median_cpu_ms'])} | #{int_or_dash(parse_s['median_allocs'])} | " \
                 "#{num(parse_s['median_wall_ms'])} | " \
                 "#{num(emit_s['median_cpu_ms'])} | #{int_or_dash(emit_s['median_allocs'])} | " \
                 "#{num(emit_s['median_wall_ms'])} | " \
                 "#{verification_label(workload['verification'])} |"
      end
      lines
    end

    def workload_section(workload)
      lines = ["### `#{workload['id']}`", ""]
      if workload["error"]
        lines << "ERROR: #{workload['error']}"
        return lines
      end

      fixture = workload["fixture"] || {}
      lines << "Fixture: `#{fixture['path']}` (#{fixture['bytes']} bytes, " \
               "sha256 `#{fixture['sha256'].to_s[0, 12]}`); lane `#{workload['lane']}`; " \
               "tier `#{workload['tier']}`."
      lines << "Verification: #{verification_label(workload['verification'])}"
      memory = memory_label(workload)
      lines << "Memory / GC: #{memory}" unless memory.empty?
      lines << ""
      lines << "| Phase | Kind | n | CPU median ms | CPU min ms | Wall median ms | " \
               "Allocs | Heap slots delta | Facts / notes |"
      lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"
      (workload["phases"] || {}).each do |name, phase|
        summary = phase["summary"] || {}
        samples = phase["samples"] || []
        heap = samples.map { |s| s["heap_live_slots_delta"] }.compact
        facts_label = facts_summary(phase)
        status = phase["status"] == "ok" ? facts_label : "FAILED: #{Array(phase['errors']).join('; ')}"
        lines << "| #{cell(name)} | #{cell(phase['kind'])} | #{samples.length} | " \
                 "#{num(summary['median_cpu_ms'])} | #{num(summary['min_cpu_ms'])} | " \
                 "#{num(summary['median_wall_ms'])} | #{int_or_dash(summary['median_allocs'])} | " \
                 "#{heap.empty? ? '-' : int_or_dash(heap.max)} | #{cell(status)} |"
      end
      lines
    end

    def memory_label(workload)
      parts = []
      rss = workload["rss_kb"]
      if rss.is_a?(Hash)
        parts << "RSS before=#{int_or_dash(rss['before'])} KiB, " \
                 "after=#{int_or_dash(rss['after'])} KiB, " \
                 "peak=#{int_or_dash(rss['peak'])} KiB"
      end
      gc = workload["gc_totals"]
      if gc.is_a?(Hash)
        parts << "GC during workload: allocated=#{int_or_dash(gc['allocated_delta'])}, " \
                 "freed=#{int_or_dash(gc['freed_delta'])}, " \
                 "major=#{int_or_dash(gc['major_gc_delta'])}, " \
                 "minor=#{int_or_dash(gc['minor_gc_delta'])}, " \
                 "heap_live_slots_delta=#{int_or_dash(gc['heap_live_slots_delta'])}"
      end
      parts.join("; ")
    end

    def facts_summary(phase)
      facts = phase["facts"]
      notes = phase["notes"]
      parts = []
      parts << notes if notes && !notes.empty?
      if facts.is_a?(Hash) && !facts.empty?
        parts << facts.map { |key, value| "#{key}=#{compact_value(value)}" }.join(", ")
      end
      parts.empty? ? "-" : parts.join("; ")
    end

    def compact_value(value)
      text = value.is_a?(String) ? value : JSON.generate(value)
      text.length > 90 ? "#{text[0, 87]}..." : text
    end

    def verification_label(verification)
      return "-" unless verification.is_a?(Hash) && !verification.empty?
      return "ERROR: #{verification['error']}" if verification["error"]

      mismatches = verification.select { |key, value| key.end_with?("_match") && value == false }
      parts = []
      if verification.keys.any? { |key| key.end_with?("_match") }
        parts << (mismatches.empty? ? "facts ok" : "MISMATCH: #{mismatches.keys.join(', ')}")
      end
      parts << "residue=#{verification['complement_residue']}" unless verification["complement_residue"].nil?
      unless verification["complement_merge_required"].nil?
        parts << "complement_merge=#{verification['complement_merge_required']}"
      end
      parts << "plan_serializable=#{verification['plan_serializable']}" unless verification["plan_serializable"].nil?
      parts << "raw_graph=#{compact_value(verification['raw_graph_facts'])}" if verification["raw_graph_facts"]
      parts << "output_bytes=#{verification['output_bytes']}" if verification["output_bytes"]
      parts.join(", ")
    end

    def evidence_section(result)
      lines = ["## Evidence (allocation sites and method calls)", ""]
      entries = []
      first_use = []
      (result["workloads"] || []).each do |workload|
        (workload["phases"] || {}).each do |name, phase|
          evidence = phase["evidence"]
          next unless evidence

          entries << [workload, name, phase, evidence]
        end
        if workload["first_use_evidence"]
          first_use << [workload, workload["first_use_evidence"]]
        end
      end
      if entries.empty? && first_use.empty?
        lines << "No evidence collected. Pass `--evidence` (and `--slow` for large " \
                 "tiers, `--evidence-large` to include evidence on large tiers) to " \
                 "tally allocation sites and method calls."
        return lines
      end

      first_use.each do |workload, payload|
        evidence = payload["first_use_evidence"] || {}
        if payload["error"]
          lines << "### First-use allocation sites: `#{workload['id']}`"
          lines << ""
          lines << "ERROR: #{payload['error']}"
          lines << ""
          next
        end
        lines << "### First-use allocation sites: `#{workload['id']}`"
        lines << ""
        alloc = evidence["allocation_sites"] || evidence
        if alloc["status"] == "ok"
          lines << "First-use operation: total_allocated_objects=#{alloc['total_allocated_objects']}, " \
                   "counted_live_objects=#{alloc['counted_live_objects']} (top #{Array(alloc['sites']).length}). " \
                   "This fresh process warms nothing: the sites include lazy requires, " \
                   "plan compilation, and autoloads paid by the first parse."
          lines << ""
          lines << "| Count | Share | Location | Source |"
          lines << "| --- | --- | --- | --- |"
          total = alloc["total_allocated_objects"].to_i
          Array(alloc["sites"]).first(12).each do |site|
            share = total.positive? ? format("%.1f%%", site["count"] * 100.0 / total) : "-"
            lines << "| #{site['count']} | #{share} | `#{site['file']}:#{site['line']}` | " \
                     "#{cell(site['source'])} |"
          end
        else
          lines << "First-use allocation sites: #{alloc['status']} #{Array(alloc['errors']).join('; ')}"
        end
        lines << ""
      end

      entries.each do |workload, name, phase, evidence|
        lines << "### `#{workload['id']}` / `#{name}`"
        lines << ""
        alloc = evidence["allocation_sites"] || {}
        if alloc["status"] == "ok"
          lines << "Allocation sites: total_allocated_objects=#{alloc['total_allocated_objects']}, " \
                   "counted_live_objects=#{alloc['counted_live_objects']} (top #{Array(alloc['sites']).length})."
          lines << ""
          lines << "| Count | Share | Location | Source |"
          lines << "| --- | --- | --- | --- |"
          total = alloc["total_allocated_objects"].to_i
          Array(alloc["sites"]).first(12).each do |site|
            share = total.positive? ? format("%.1f%%", site["count"] * 100.0 / total) : "-"
            lines << "| #{site['count']} | #{share} | `#{site['file']}:#{site['line']}` | " \
                     "#{cell(site['source'])} |"
          end
        else
          lines << "Allocation sites: #{alloc['status']} #{Array(alloc['errors']).join('; ')}"
        end
        lines << ""
        calls = evidence["method_calls"] || {}
        if calls["status"] == "ok"
          lines << "Method calls: total_calls=#{calls['total_calls']} " \
                   "(top #{Array(calls['calls']).length})."
          lines << ""
          lines << "| Count | Share | Method |"
          lines << "| --- | --- | --- |"
          total = calls["total_calls"].to_i
          Array(calls["calls"]).first(12).each do |entry|
            share = total.positive? ? format("%.1f%%", entry["count"] * 100.0 / total) : "-"
            lines << "| #{entry['count']} | #{share} | `#{cell(entry['method'])}` |"
          end
        else
          lines << "Method calls: #{calls['status']} #{Array(calls['errors']).join('; ')}"
        end
        lines << ""
      end
      lines
    end

    def cell(value)
      value.to_s.gsub(/[\\|]/) { |char| "\\#{char}" }.gsub(/[\r\n]+/, " ")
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
