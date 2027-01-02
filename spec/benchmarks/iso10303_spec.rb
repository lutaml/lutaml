# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../../benchmark/competitive/lib/iso10303"

RSpec.describe "ISO 10303 external workloads" do
  def write_json(path, value)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(value))
  end

  def build_paths(dir)
    source_root = File.join(dir, "source")
    mxg = File.join(dir, "mxg")
    FileUtils.mkdir_p(source_root)
    FileUtils.mkdir_p(mxg)
    File.write(File.join(source_root, "document.adoc"), "= Title\n\nText\n")
    File.write(File.join(mxg, "Gemfile"), "source \"https://rubygems.org\"\n")
    FileUtils.mkdir_p(File.join(dir, "documents", "iso-10303-41"))
    File.write(File.join(dir, "documents", "iso-10303-41", "input.yml"),
               "id: iso-10303-41\n")
    File.write(File.join(dir, "input.yml"), <<~YAML)
      schema_version: "1"
      data_sources:
        - {id: a, file: documents/a/input.yml, kind: metanorma:collection@1}
        - {id: b, file: documents/b/input.yml, kind: metanorma:collection@1}
    YAML
    env = {
      "ISO10303_PART41_SOURCE_ROOT" => source_root,
      "MXG_WORKTREE" => mxg,
      "ISO10303_PART41_LOG" => File.join(dir, "isolate-41.log"),
      "ISO10303_SRL_PEAK_JSON" => File.join(dir, "srl-peak.json"),
    }
    CompetitiveBench::Iso10303.paths(root: dir, env: env)
  end

  it "probes available paths, descriptor counts, and exact commands" do
    Dir.mktmpdir do |dir|
      paths = build_paths(dir)
      probe = CompetitiveBench::Iso10303.probe(paths)

      expect(probe.dig("part41", "status")).to eq("available")
      expect(probe.dig("srl", "status")).to eq("available")
      expect(probe.dig("srl", "descriptor_count")).to eq(2)
      expect(probe.dig("commands", "part41")).to include("mxg build input.yml")
      expect(probe.dig("commands", "part41")).to include("--staged-shard-isolate iso-10303-41")
      expect(probe.dig("commands", "part41")).to include("--staged-workers 1")
      expect(probe.dig("commands", "srl")).not_to include("--staged-shard-isolate")
    end
  end

  it "reports unavailable with an exact command when paths are absent" do
    Dir.mktmpdir do |dir|
      paths = CompetitiveBench::Iso10303.paths(
        root: File.join(dir, "missing"),
        env: { "MXG_WORKTREE" => File.join(dir, "mxg") },
      )
      entries = CompetitiveBench::Iso10303.measure(all_paths: paths)
      by_id = entries.to_h { |entry| [entry["id"], entry] }

      expect(by_id["iso10303-part41"]["status"]).to eq("unavailable")
      expect(by_id["iso10303-part41"]["reason"]).to include("--iso10303-run-part41")
      expect(by_id["iso10303-part41"]["command"]).to include("bundle exec ./mxg build input.yml")
      expect(by_id["iso10303-srl"]["status"]).to eq("unavailable")
      expect(by_id["iso10303-srl"]["reason"]).to include("--iso10303-run-srl")
      expect(by_id["iso10303-srl"]["command"]).to include("bundle exec ./mxg build input.yml")
    end
  end

  it "ingests part41 report/log and SRL peak artifacts into metrics and checks" do
    Dir.mktmpdir do |dir|
      paths = build_paths(dir)
      write_json(paths["part41_report"], {
                   "status" => "ok",
                   "duration_ms" => 718_318.26,
                   "memory_kb" => 222_032,
                   "steps" => [
                     { "target" => "parts/iso-10303-41/parsed-document",
                       "duration_ms" => 66_504.6, "memory_kb" => 1_501_152 },
                     { "target" => "parts/iso-10303-41/attached-document",
                       "duration_ms" => 31_644.62, "memory_kb" => 2_116_608 },
                     { "target" => "parts/iso-10303-41/part-html",
                       "duration_ms" => 465_078.14, "memory_kb" => 4_157_312 },
                     { "target" => "parts/iso-10303-41/schema-docs-html",
                       "duration_ms" => 70_587.5, "memory_kb" => 4_186_848 },
                     { "target" => "parts/iso-10303-41/preprocessed-document",
                       "duration_ms" => 2_897.85, "memory_kb" => 612_160 },
                   ],
                 })
      File.write(paths["part41_log"], <<~LOG)
        [metanorma] Info: Stage semantic (document.adoc): 126.3s
        [metanorma] Info: Stage presentation (document.adoc): 292.6s
        [metanorma] Info: Stage html (document.adoc): 26.2s
        [metanorma] Info: Stage xml (document.adoc): 0.4s
        [metanorma] Info: Compile total (document.adoc): 446.6s
        [metanorma] Info: Compile total (doc_action_schema.adoc): 3.5s
        [metanorma] Info: Compile total (doc_approval_schema.adoc): 3.7s
              721.79 real       583.49 user        41.59 sys
             4287332352  maximum resident set size
      LOG
      FileUtils.mkdir_p(File.dirname(paths["part41_preprocessed"]))
      File.write(paths["part41_preprocessed"], "line1\nline2\n")
      FileUtils.mkdir_p(File.dirname(paths["part41_semantic_xml"]))
      File.write(paths["part41_semantic_xml"], "<x/>")
      File.write(paths["part41_presentation_xml"], "<p/>")
      File.write(paths["part41_html"], "<html/>")
      write_json(paths["srl_peak_json"], {
                   "wall_s" => 1200.5,
                   "peak_rss_bytes" => 7_500_000_000,
                   "workers" => 2,
                   "measured_at" => "2026-01-02T00:00:00Z",
                 })

      entries = CompetitiveBench::Iso10303.measure(all_paths: paths)
      by_id = entries.to_h { |entry| [entry["id"], entry] }
      part41 = by_id.fetch("iso10303-part41")
      metrics = part41.fetch("metrics")
      expect(part41["status"]).to eq("ok")
      expect(metrics["wall_s"]).to eq(721.79)
      expect(metrics["report_wall_s"]).to eq(718.318)
      expect(metrics["peak_rss_gb"]).to be_within(0.001).of(4.287)
      expect(metrics["parse_s"]).to eq(66.505)
      expect(metrics["attach_s"]).to eq(31.645)
      expect(metrics["part_html_s"]).to eq(465.078)
      expect(metrics["semantic_s"]).to eq(126.3)
      expect(metrics["presentation_s"]).to eq(292.6)
      expect(metrics["html_s"]).to eq(26.2)
      expect(metrics["schema_docs_compile_s"]).to eq(7.2)
      expect(metrics["preprocessed_lines"]).to eq(2)
      expect(part41["checks"].map { |c| [c["name"], c["passed"]] }).to eq(
        [["part41-wall-under-60s", false], ["part41-peak-rss-under-8gb", true]],
      )

      srl = by_id.fetch("iso10303-srl")
      expect(srl["status"]).to eq("ok")
      expect(srl.dig("metrics", "peak_rss_gb")).to eq(7.5)
      expect(srl.dig("metrics", "wall_s")).to eq(1200.5)
      expect(srl["checks"].first["passed"]).to be(true)
      expect(srl["command"]).to include("--staged-workers 2")
    end
  end

  it "reports the process tree RSS of the current process when ps is available" do
    rss = CompetitiveBench::Iso10303.process_tree_rss_kb(Process.pid)
    expect(rss.nil? || rss.positive?).to be(true)
  end
end
