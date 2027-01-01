# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require_relative "../../benchmark/competitive/lib/sota_targets"

RSpec.describe "Competitive benchmark SOTA targets" do
  def write_targets(dir, targets)
    path = File.join(dir, "targets.json")
    File.write(path, JSON.generate({ "schema" => "lutaml-sota-targets-v1",
                                     "methodology" => "test methodology",
                                     "targets" => targets }))
    path
  end

  def sample_result
    {
      "suites" => [
        {
          "id" => "formats",
          "cases" => [
            { "id" => "case/stretch", "status" => "ok",
              "metrics" => { "summary" => { "median_allocs" => 1200,
                                            "median_cpu_ms" => 4.0 } } },
            { "id" => "case/baseline", "status" => "ok",
              "metrics" => { "summary" => { "median_allocs" => 2400,
                                            "median_cpu_ms" => 1.0 } } },
            { "id" => "case/floor", "status" => "ok",
              "metrics" => { "summary" => { "median_allocs" => 2100,
                                            "median_cpu_ms" => 2.0 } } },
            { "id" => "case/missing_metric", "status" => "ok",
              "metrics" => { "summary" => {} } },
            { "id" => "case/failed", "status" => "failed", "metrics" => {} },
          ],
        },
      ],
      "loads" => [
        { "target" => "lutaml/model", "status" => "ok",
          "summary" => { "median_features" => 416,
                         "median_require_cpu_ms" => 220.0,
                         "median_require_allocs" => 100_000 } },
        { "target" => "leptris", "status" => "ok",
          "summary" => { "median_require_cpu_ms" => 25.0 } },
        { "target" => "broken", "status" => "failed", "error" => "probe failed" },
      ],
    }
  end

  it "classifies deterministic, ratio, load, and missing targets" do
    targets = [
      { "id" => "per-object-stretch", "suite" => "formats",
        "case_id" => "case/stretch", "metric" => "median_allocs",
        "divisor" => 10, "floor" => 150, "stretch" => 130, "unit" => "per object" },
      { "id" => "ratio-floor", "suite" => "formats",
        "case_id" => "case/stretch", "baseline_case_id" => "case/baseline",
        "metric" => "median_cpu_ms", "ratio" => true, "floor" => 5, "stretch" => 3 },
      { "id" => "allocs-floor", "suite" => "formats",
        "case_id" => "case/floor", "metric" => "median_allocs",
        "floor" => 2200, "stretch" => 1500 },
      { "id" => "allocs-below-floor", "suite" => "formats",
        "case_id" => "case/stretch", "metric" => "median_allocs",
        "floor" => 1000, "stretch" => 500 },
      { "id" => "missing-case", "suite" => "formats",
        "case_id" => "case/not-run", "metric" => "median_allocs",
        "floor" => 10, "stretch" => 5 },
      { "id" => "failed-case", "suite" => "formats",
        "case_id" => "case/failed", "metric" => "median_allocs",
        "floor" => 10, "stretch" => 5 },
      { "id" => "load-features", "suite" => "loads",
        "load_target" => "lutaml/model", "metric" => "median_features",
        "floor" => 300, "stretch" => 150 },
      { "id" => "load-ratio", "suite" => "loads",
        "load_target" => "lutaml/model", "baseline_load_target" => "leptris",
        "metric" => "median_require_cpu_ms", "ratio" => true,
        "floor" => 6, "stretch" => 3 },
      { "id" => "broken-load-ratio", "suite" => "loads",
        "load_target" => "lutaml/model", "baseline_load_target" => "broken",
        "metric" => "median_require_cpu_ms", "ratio" => true,
        "floor" => 6, "stretch" => 3 },
    ]

    Dir.mktmpdir do |dir|
      path = write_targets(dir, targets)
      evaluated = CompetitiveBench::SotaTargets.evaluate(sample_result, path)
      rows = evaluated["rows"].to_h { |row| [row["id"], row] }

      expect(rows["per-object-stretch"]["actual"]).to eq(120.0)
      expect(rows["per-object-stretch"]["status"]).to eq("stretch")
      expect(rows["ratio-floor"]["actual"]).to eq(4.0)
      expect(rows["ratio-floor"]["status"]).to eq("floor")
      expect(rows["allocs-floor"]["status"]).to eq("floor")
      expect(rows["allocs-below-floor"]["status"]).to eq("below_floor")
      expect(rows["missing-case"]["status"]).to eq("no_data")
      expect(rows["missing-case"]["actual"]).to be_nil
      expect(rows["failed-case"]["status"]).to eq("no_data")
      expect(rows["load-features"]["actual"]).to eq(416.0)
      expect(rows["load-features"]["status"]).to eq("below_floor")
      expect(rows["load-ratio"]["actual"]).to eq(8.8)
      expect(rows["load-ratio"]["status"]).to eq("below_floor")
      expect(rows["broken-load-ratio"]["status"]).to eq("no_data")

      expect(evaluated["summary"]).to eq(
        "total" => 9, "stretch" => 1, "floor" => 2,
        "below_floor" => 3, "no_data" => 3
      )
    end
  end

  it "evaluates external workload targets and reports no_data when unavailable" do
    result = sample_result.merge(
      "external_workloads" => [
        { "id" => "iso10303-part41", "status" => "ok",
          "metrics" => { "wall_s" => 721.79, "peak_rss_gb" => 4.287 } },
        { "id" => "iso10303-srl", "status" => "unavailable",
          "reason" => "no full SRL measurement artifact", "metrics" => {} },
      ],
    )
    targets = [
      { "id" => "part41-wall", "suite" => "iso10303",
        "external_workload" => "iso10303-part41", "metric" => "wall_s",
        "floor" => 60.0, "stretch" => 30.0, "unit" => "s" },
      { "id" => "part41-rss", "suite" => "iso10303",
        "external_workload" => "iso10303-part41", "metric" => "peak_rss_gb",
        "floor" => 4.5, "stretch" => 3.0, "unit" => "GB" },
      { "id" => "srl-rss", "suite" => "iso10303",
        "external_workload" => "iso10303-srl", "metric" => "peak_rss_gb",
        "floor" => 8.0, "stretch" => 6.0, "unit" => "GB" },
      { "id" => "missing-external", "suite" => "iso10303",
        "external_workload" => "not-run", "metric" => "wall_s",
        "floor" => 60.0, "stretch" => 30.0 },
    ]

    Dir.mktmpdir do |dir|
      evaluated = CompetitiveBench::SotaTargets.evaluate(
        result, write_targets(dir, targets)
      )
      rows = evaluated["rows"].to_h { |row| [row["id"], row] }

      expect(rows["part41-wall"]["actual"]).to eq(721.79)
      expect(rows["part41-wall"]["status"]).to eq("below_floor")
      expect(rows["part41-wall"]["external_workload"]).to eq("iso10303-part41")
      expect(rows["part41-rss"]["actual"]).to eq(4.287)
      expect(rows["part41-rss"]["status"]).to eq("floor")
      expect(rows["srl-rss"]["status"]).to eq("no_data")
      expect(rows["srl-rss"]["reason"]).to include("unavailable")
      expect(rows["missing-external"]["status"]).to eq("no_data")
      expect(rows["missing-external"]["reason"]).to include("--iso10303")
    end
  end

  it "defines a valid targets file and never estimates missing cases" do
    definitions = CompetitiveBench::SotaTargets.load_targets
    targets = definitions.fetch("targets")

    expect(definitions["schema"]).to eq("lutaml-sota-targets-v1")
    expect(targets).not_to be_empty
    ids = targets.map { |target| target["id"] }
    expect(ids.uniq.length).to eq(ids.length)

    targets.each do |target|
      expect(target["floor"]).to be_a(Numeric)
      expect(target["stretch"]).to be_a(Numeric)
      if target["direction"] != "higher_is_better"
        expect(target["floor"]).to be >= target["stretch"]
      end
    end

    evaluated = CompetitiveBench::SotaTargets.evaluate({ "suites" => [], "loads" => [] })
    expect(evaluated["summary"]["no_data"]).to eq(targets.length)
    expect(evaluated["rows"].all? { |row| row["actual"].nil? }).to be(true)
  end
end
