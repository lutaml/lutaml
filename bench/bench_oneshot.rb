#!/usr/bin/env ruby
# frozen_string_literal: true

# One-shot / cold-start benchmark.
#
#   bundle exec ruby -Ilib bench/bench_oneshot.rb
#   SAMPLES=7 bundle exec ruby -Ilib bench/bench_oneshot.rb
#
# Every measured point is a fresh Ruby process that loads the library,
# reads the fixture, runs one operation, and exits. Two numbers are
# reported:
#
#   * total CPU ms: process CPU from worker entry through library load and
#     operation (the one-shot cost a CLI user pays);
#   * op CPU ms: the timed operation only (parse or serialize), excluding
#     library load and setup parses needed by to_* cases;
#   * wall ms: parent-observed process wall time, including Ruby/Bundler
#     boot, require, operation, and exit.
#
# Run under `bundle exec` so the same dependency set resolves for every
# worker. Competitor cases use the same fixture and process harness.

require "open3"
require "rbconfig"
require "tmpdir"

module OneshotBench
  SAMPLES = Integer(ENV.fetch("SAMPLES", "5"))
  ROOT = File.expand_path("..", __dir__)
  WORKER = File.expand_path("oneshot_worker.rb", __dir__)

  Case = Struct.new(:group, :label, :op, :lane, :adapter, :file, keyword_init: true)

  CASES = [
    Case.new(group: "Startup", label: "require lutaml/model",
             op: "startup", lane: "auto", adapter: "-", file: nil),
    Case.new(group: "JSON", label: "lutaml native auto from_json",
             op: "from_json", lane: "auto", adapter: "-", file: "fixture.json"),
    Case.new(group: "JSON", label: "lutaml ruby lane from_json",
             op: "from_json", lane: "ruby", adapter: "-", file: "fixture.json"),
    Case.new(group: "JSON", label: "stdlib JSON.parse",
             op: "json_parse", lane: "-", adapter: "-", file: "fixture.json"),
    Case.new(group: "JSON", label: "lutaml native auto to_json",
             op: "to_json", lane: "auto", adapter: "-", file: "fixture.json"),
    Case.new(group: "JSON", label: "lutaml ruby lane to_json",
             op: "to_json", lane: "ruby", adapter: "-", file: "fixture.json"),
    Case.new(group: "JSON", label: "stdlib JSON.generate",
             op: "json_generate", lane: "-", adapter: "-", file: "fixture.json"),
    Case.new(group: "XML", label: "lutaml leptris from_xml",
             op: "from_xml", lane: "-", adapter: "leptris", file: "fixture.xml"),
    Case.new(group: "XML", label: "lutaml nokogiri from_xml",
             op: "from_xml", lane: "-", adapter: "nokogiri", file: "fixture.xml"),
    Case.new(group: "XML", label: "Nokogiri::XML parse",
             op: "nokogiri_parse", lane: "-", adapter: "-", file: "fixture.xml"),
    Case.new(group: "XML", label: "lutaml leptris to_xml",
             op: "to_xml", lane: "-", adapter: "leptris", file: "fixture.xml"),
    Case.new(group: "XML", label: "lutaml nokogiri to_xml",
             op: "to_xml", lane: "-", adapter: "nokogiri", file: "fixture.xml"),
    Case.new(group: "XML", label: "Nokogiri to_xml",
             op: "nokogiri_to_xml", lane: "-", adapter: "-", file: "fixture.xml"),
    Case.new(group: "YAML", label: "lutaml native auto from_yaml",
             op: "from_yaml", lane: "auto", adapter: "-", file: "fixture.yaml"),
    Case.new(group: "YAML", label: "lutaml ruby lane from_yaml",
             op: "from_yaml", lane: "ruby", adapter: "-", file: "fixture.yaml"),
    Case.new(group: "YAML", label: "Psych.safe_load",
             op: "psych_load", lane: "-", adapter: "-", file: "fixture.yaml"),
    Case.new(group: "YAML", label: "lutaml native auto to_yaml",
             op: "to_yaml", lane: "auto", adapter: "-", file: "fixture.yaml"),
    Case.new(group: "YAML", label: "lutaml ruby lane to_yaml",
             op: "to_yaml", lane: "ruby", adapter: "-", file: "fixture.yaml"),
    Case.new(group: "YAML", label: "Psych.dump",
             op: "psych_dump", lane: "-", adapter: "-", file: "fixture.json"),
  ].freeze

  module_function

  def median(values)
    sorted = values.sort
    sorted[sorted.size / 2]
  end

  def worker_cmd(op_name, lane, adapter, path)
    [RbConfig.ruby, "-I", File.join(ROOT, "lib"), WORKER, op_name, lane, adapter, path.to_s]
  end

  def run_worker(op_name, lane, adapter, path)
    stdout, stderr, status = Open3.capture3(*worker_cmd(op_name, lane, adapter, path))
    unless status.success?
      raise "worker failed (#{op_name} #{lane} #{adapter}):\n#{stderr}"
    end

    fields = stdout.lines.last.to_s.strip.split("\t")
    unless fields.size == 4
      raise "worker produced unexpected output for #{op_name}: #{stdout.inspect}"
    end

    fields.map(&:to_f)
  end

  def measure_case(test_case, dir)
    wall = []
    op_cpu = []
    total_cpu = []
    allocs = []
    bytes = []
    SAMPLES.times do
      path = test_case.file ? File.join(dir, test_case.file) : nil
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      elapsed_ms, allocated, output_bytes, load_ms =
        run_worker(test_case.op, test_case.lane, test_case.adapter, path)
      wall << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000)
      op_cpu << elapsed_ms
      total_cpu << (load_ms + elapsed_ms)
      allocs << allocated
      bytes << output_bytes
    end
    {
      wall: median(wall),
      op_cpu: median(op_cpu),
      total_cpu: median(total_cpu),
      allocs: median(allocs).to_i,
      bytes: median(bytes).to_i,
    }
  end

  def setup_fixtures(dir)
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby, "-I", File.join(ROOT, "lib"), WORKER, "setup", dir
    )
    return if status.success?

    raise "fixture setup failed:\n#{stdout}\n#{stderr}"
  end

  def print_table(results)
    puts "|==="
    puts "| Group | Case | Wall ms | Total CPU ms | Op CPU ms | Allocs | Bytes"
    results.each do |test_case, row|
      puts "| #{test_case.group}"
      puts "| #{test_case.label}"
      puts format(
        "| %<wall>.2f | %<total>.2f | %<op>.2f | %<allocs>d | %<bytes>d",
        wall: row[:wall], total: row[:total_cpu], op: row[:op_cpu],
        allocs: row[:allocs], bytes: row[:bytes]
      )
      puts
    end
    puts "|==="
  end

  def main
    Dir.mktmpdir("lutaml-oneshot") do |dir|
      setup_fixtures(dir)
      results = CASES.map { |test_case| [test_case, measure_case(test_case, dir)] }
      print_table(results)
    end
    0
  end
end

exit OneshotBench.main if $PROGRAM_NAME == __FILE__
