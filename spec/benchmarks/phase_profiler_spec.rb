# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../../benchmark/competitive/lib/phase_profiler"
require_relative "../../benchmark/competitive/lib/phase_report"

RSpec.describe "Phase-level performance profiler" do
  describe "deterministic fixtures and baselines" do
    it "derives stable repository facts and raw XML/Turtle facts" do
      data = CompetitiveBench::FormatFixtures.repository_data("small")
      facts = CompetitiveBench::FormatFixtures.repository_facts(data)

      expect(facts).to include(
        "schema_count" => 4,
        "entity_count" => 24,
        "attribute_count" => 96,
        "where_rule_count" => 12,
        "first_schema_name" => "Schema_00",
        "last_schema_name" => "Schema_03",
      )
      expect(CompetitiveBench::FormatFixtures.xml_raw_facts("small")).to eq(
        "root_name" => "repository",
        "element_count" => 137,
      )
      expect(CompetitiveBench::FormatFixtures.turtle_raw_facts("small")).to eq(
        "subject_count" => 1,
        "statement_count" => 14,
        "label_count" => 10,
      )
    end

    it "writes byte-identical fixtures on repeated generation" do
      formats = %w[json xml turtle hash]
      Dir.mktmpdir do |first|
        Dir.mktmpdir do |second|
          a = CompetitiveBench::FormatFixtures.write(first, formats: formats, scales: ["small"])
          b = CompetitiveBench::FormatFixtures.write(second, formats: formats, scales: ["small"])
          formats.each do |format|
            key = "#{format}/small"
            expect(a.fetch(key)["sha256"]).to eq(b.fetch(key)["sha256"])
            expect(a.fetch(key)["bytes"]).to eq(b.fetch(key)["bytes"])
            expect(a.fetch(key)["bytes"]).to be_positive
          end
          expect(a.dig("xml/small", "raw_facts", "element_count")).to eq(137)
          expect(a.dig("turtle/small", "raw_facts", "statement_count")).to eq(14)
        end
      end
    end

    it "round-trips raw stdlib JSON through the baseline registry" do
      baselines = CompetitiveBench::Baselines
      json = CompetitiveBench::FormatFixtures.render("json", "small")
      parsed = baselines.parse_kv("stdlib_json", "json", json)
      normalized = CompetitiveBench::FormatFixtures.normalize_repository_data(parsed)
      expected = CompetitiveBench::FormatFixtures.repository_facts(
        CompetitiveBench::FormatFixtures.repository_data("small"),
      )

      expect(normalized).to eq(
        CompetitiveBench::FormatFixtures.normalize_repository_data(
          CompetitiveBench::FormatFixtures.repository_data("small"),
        ),
      )
      expect(CompetitiveBench::FormatFixtures.repository_facts(normalized)).to eq(expected)
      expect(baselines.dump_kv("stdlib_json", "json", parsed)).to eq(json)
      expect(baselines.probe("stdlib_json")["status"]).to eq("available")
      expect(baselines.raw_kv_specs("json").map { |spec| spec["engine"] })
        .to include("stdlib_json")
    end
  end

  describe "process and phase measurement" do
    it "classifies host load against logical CPU count" do
      stats = CompetitiveBench::ProcessStats

      expect(stats.load_status([0.4, 0.3, 0.2], 10)).to include(
        "status" => "quiet", "load_per_cpu" => 0.04,
      )
      expect(stats.load_status([8.0, 7.0, 6.0], 10)).to include(
        "status" => "loaded", "load_per_cpu" => 0.8,
      )
      expect(stats.load_status(nil, 10)["status"]).to eq("unknown")
      expect(stats.load_status([1.0], 0)["status"]).to eq("unknown")
      current_rss = stats.current_rss_kb
      peak_rss = stats.peak_rss_kb
      expect(current_rss.nil? || current_rss.positive?).to be(true)
      expect(peak_rss.nil? || peak_rss.positive?).to be(true)
    end

    it "measures samples with allocations and restores configuration" do
      phase = CompetitiveBench::PhaseProfiler::Phase.new(
        name: "demo", kind: "end_to_end",
        callable: -> { Array.new(20) { +"x" } }
      )
      measured = CompetitiveBench::PhaseProfiler.measure_phase(
        phase, samples: 2, warmup: 1
      )

      expect(measured["errors"]).to be_nil
      expect(measured["status"]).to eq("ok")
      expect(measured["samples"].length).to eq(2)
      expect(measured["summary"]["sample_count"]).to eq(2)
      expect(measured["samples"].all? { |row| row["allocs"].positive? }).to be(true)
      expect(measured["summary"]["median_allocs"]).to be > 0
    end

    it "restores native lane configuration after a phase" do
      original = Lutaml::Model::Config.native_kv_lane
      begin
        Lutaml::Model::Config.native_kv_lane = :ruby
        inside = CompetitiveBench::PhaseProfiler.with_config(native_kv_lane: :auto) do
          Lutaml::Model::Config.native_kv_lane
        end
        expect(inside).to eq(:auto)
        expect(Lutaml::Model::Config.native_kv_lane).to eq(:ruby)
      ensure
        Lutaml::Model::Config.native_kv_lane = original
      end
    end

    it "tallies allocation sites and method calls as evidence" do
      evidence = CompetitiveBench::PhaseEvidence

      sites = evidence.allocation_sites(limit: 5, repo_root: Dir.pwd) do
        Array.new(25) { Object.new }
      end
      expect(sites["status"]).to eq("ok")
      expect(sites["total_allocated_objects"]).to be >= 25
      expect(sites["counted_live_objects"]).to be >= 25
      expect(sites["sites"]).not_to be_empty
      expect(sites["sites"].first["count"]).to be > 0

      calls = evidence.method_calls(limit: 5) { 3.times { "a".upcase } }
      expect(calls["status"]).to eq("ok")
      expect(calls["total_calls"]).to be >= 3
      expect(calls["calls"]).not_to be_empty
    end
  end

  describe "report rendering" do
    def profile_result(load_caveat:)
      {
        "generated_at" => "2026-01-01T00:00:00Z",
        "command" => "bundle exec ruby benchmark/competitive/profile_phases.rb",
        "settings" => { "samples" => 1, "warmup" => 1, "slow" => false,
                        "evidence" => false, "only" => nil },
        "environment" => {
          "os" => "TestOS", "cpu" => { "model" => "TestChip", "logical_count" => 4 },
          "ruby" => { "version" => RUBY_VERSION, "platform" => RUBY_PLATFORM,
                      "yjit" => false },
          "git" => { "commit" => "abc123", "branch" => "test",
                     "tracked_changes" => false },
          "native" => { "loaded" => false, "version" => nil,
                        "kv_plan" => false, "xml_plan" => false },
          "library_version" => "0.0.0",
          "load_average" => { "start" => [0.2, 0.2, 0.2],
                              "end" => [0.2, 0.2, 0.2] },
          "load_status" => { "status" => load_caveat ? "loaded" : "quiet",
                             "load_per_cpu" => load_caveat ? 2.0 : 0.05,
                             "quiet_threshold_per_cpu" => 0.5 },
          "load_caveat" => load_caveat
        },
        "loads" => [],
        "outputs" => { "json" => "phase.json", "markdown" => "phase.md" },
        "workloads" => [
          {
            "id" => "kv/json/small/ruby", "family" => "json", "tier" => "small",
            "lane" => "ruby",
            "fixture" => { "path" => "formats/json/small.json", "bytes" => 10,
                           "sha256" => "abcdef123456" },
            "verification" => { "parsed_facts_match" => true },
            "phases" => {
              "end_to_end_parse" => {
                "kind" => "end_to_end", "status" => "ok",
                "samples" => [{ "cpu_ms" => 1.0, "wall_ms" => 1.0, "allocs" => 5,
                                "heap_live_slots_delta" => 5 }],
                "summary" => { "median_cpu_ms" => 1.0, "min_cpu_ms" => 1.0,
                               "median_wall_ms" => 1.0, "median_allocs" => 5 },
                "facts" => { "class" => "Hash" }
              },
            }
          },
        ],
      }
    end

    it "renders phase tables, verification, and the load caveat" do
      markdown = CompetitiveBench::PhaseReport.render(profile_result(load_caveat: true))

      expect(markdown).to include("# LutaML phase-level performance profile")
      expect(markdown).to include("Host load caveat")
      expect(markdown).to include("kv/json/small/ruby")
      expect(markdown).to include("end_to_end_parse")
      expect(markdown).to include("facts ok")
      expect(markdown).to include("No evidence collected")
    end

    it "does not emit the caveat on a quiet host" do
      markdown = CompetitiveBench::PhaseReport.render(profile_result(load_caveat: false))

      expect(markdown).to include("within the quiet threshold")
      expect(markdown).not_to include("Host load caveat")
    end

    it "escapes backslashes, pipes, and newlines in Markdown table cells" do
      escaped = CompetitiveBench::PhaseReport.cell("a\\|b\nc")

      expect(escaped).to eq("a\\\\\\|b c")
      expect(escaped).not_to include("\n")
    end
  end
end
