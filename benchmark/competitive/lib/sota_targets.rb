# frozen_string_literal: true

# SOTA target evaluation for the competitive benchmark harness.
#
# Targets live in benchmark/competitive/targets.json. Each target names a
# case (or a load probe), a metric, optional per-unit divisor, optional
# baseline case for a same-run ratio, and a floor/stretch pair. A target is
# deterministic (allocation counts, loaded features, per-object allocations)
# or a same-run ratio against a raw/baseline lane so host load cancels.
# Missing cases or metrics report "no_data"; nothing is estimated.

require "json"
require_relative "harness"

module CompetitiveBench
  module SotaTargets
    TARGETS_PATH = File.join(CompetitiveBench::ROOT, "targets.json")

    module_function

    def load_targets(path = TARGETS_PATH)
      return { "schema" => "lutaml-sota-targets-v1", "targets" => [] } unless File.exist?(path)

      JSON.parse(File.read(path, encoding: "UTF-8"))
    end

    def evaluate(result, path = TARGETS_PATH)
      definitions = load_targets(path)
      cases = index_cases(result)
      loads = index_loads(result)
      external = index_external(result)
      rows = Array(definitions["targets"]).map do |target|
        evaluate_target(target, cases, loads, external)
      end
      {
        "schema" => "lutaml-sota-targets-evaluation-v1",
        "definitions_schema" => definitions["schema"],
        "definitions" => definitions["methodology"],
        "summary" => summarize(rows),
        "rows" => rows,
      }
    end

    def index_external(result)
      Array(result["external_workloads"]).each_with_object({}) do |entry, out|
        next unless entry["id"]

        out[entry["id"]] = entry
      end
    end

    def index_cases(result)
      cases = {}
      Array(result["suites"]).each do |suite|
        Array(suite["cases"]).each do |entry|
          cases[entry["id"]] = entry
        end
      end
      cases
    end

    def index_loads(result)
      Array(result["loads"]).each_with_object({}) do |entry, out|
        next unless entry["target"]

        out[entry["target"]] = entry
      end
    end

    def evaluate_target(target, cases, loads, external = {})
      metric = target.fetch("metric")
      base = {
        "id" => target.fetch("id"),
        "description" => target["description"],
        "suite" => target["suite"],
        "metric" => metric,
        "direction" => target["direction"] || "lower_is_better",
        "unit" => target["unit"],
        "floor" => target["floor"],
        "stretch" => target["stretch"],
        "divisor" => target["divisor"],
        "ratio" => target["ratio"] == true,
        "case_id" => target["case_id"],
        "baseline_case_id" => target["baseline_case_id"],
        "load_target" => target["load_target"],
        "baseline_load_target" => target["baseline_load_target"],
        "external_workload" => target["external_workload"],
        "basis" => target["basis"],
      }

      value, reason = resolve_value(target, cases, loads, external)
      if value.nil?
        return base.merge(
          "actual" => nil,
          "status" => "no_data",
          "reason" => reason || "metric unavailable in this run",
        )
      end

      actual = target["divisor"] ? value.to_f / target["divisor"].to_f : value.to_f
      actual = actual.round(3)
      status = classify(actual, target.fetch("floor"), target.fetch("stretch"),
                        base["direction"])
      base.merge(
        "actual" => actual,
        "raw_value" => value,
        "status" => status,
      )
    end

    def resolve_value(target, cases, loads, external = {})
      if target["external_workload"]
        name = target["external_workload"]
        entry = external[name]
        if entry.nil?
          return [nil, "external workload #{name.inspect} not measured in this run " \
                       "(pass --iso10303 to the harness)"]
        end
        unless entry["status"] == "ok"
          return [nil, "external workload #{name} is #{entry['status']}: #{entry['reason']}"]
        end
        metric = target.fetch("metric")
        value = entry.dig("metrics", metric)
        return [nil, "external workload metric #{metric} missing"] if value.nil?

        return [value, nil]
      end

      if target["load_target"]
        entry = loads[target["load_target"]]
        return [nil, "load target #{target['load_target'].inspect} not run"] if entry.nil?
        return [nil, "load target failed: #{entry['error']}"] if entry["status"] != "ok"

        metric = target.fetch("metric")
        value = entry.dig("summary", metric)
        return [nil, "load metric #{metric} missing"] if value.nil?

        if target["baseline_load_target"]
          baseline_entry = loads[target["baseline_load_target"]]
          return [nil, "baseline load target #{target['baseline_load_target'].inspect} not run"] if baseline_entry.nil?

          baseline = baseline_entry.dig("summary", metric)
          return [nil, "baseline load metric missing"] if baseline.nil? || baseline.to_f.zero?
          return [nil, "baseline load target failed"] if baseline_entry["status"] != "ok"

          return [value.to_f / baseline.to_f, nil]
        end
        return [value, nil]
      end

      case_entry = cases[target["case_id"]]
      return [nil, "case #{target['case_id'].inspect} not run"] if case_entry.nil?
      if case_entry["status"] != "ok"
        return [nil, "case status #{case_entry['status']}"]
      end

      metric = target.fetch("metric")
      value = case_entry.dig("metrics", "summary", metric)
      return [nil, "metric #{metric} missing"] if value.nil?

      if target["baseline_case_id"]
        baseline_entry = cases[target["baseline_case_id"]]
        return [nil, "baseline case #{target['baseline_case_id'].inspect} not run"] if baseline_entry.nil?
        if baseline_entry["status"] != "ok"
          return [nil, "baseline case status #{baseline_entry['status']}"]
        end
        baseline = baseline_entry.dig("metrics", "summary", metric)
        return [nil, "baseline metric #{metric} missing"] if baseline.nil? || baseline.to_f.zero?

        return [value.to_f / baseline.to_f, nil]
      end

      [value, nil]
    end

    def classify(actual, floor, stretch, direction)
      if direction == "higher_is_better"
        return "stretch" if actual >= stretch.to_f
        return "floor" if actual >= floor.to_f
      else
        return "stretch" if actual <= stretch.to_f
        return "floor" if actual <= floor.to_f
      end
      "below_floor"
    end

    def summarize(rows)
      {
        "total" => rows.length,
        "stretch" => rows.count { |row| row["status"] == "stretch" },
        "floor" => rows.count { |row| row["status"] == "floor" },
        "below_floor" => rows.count { |row| row["status"] == "below_floor" },
        "no_data" => rows.count { |row| row["status"] == "no_data" },
      }
    end
  end
end
