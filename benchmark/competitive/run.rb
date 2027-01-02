#!/usr/bin/env ruby
# frozen_string_literal: true

# Competitive benchmark harness entrypoint.
#
#   bundle exec ruby benchmark/competitive/run.rb [options]
#
# Emits raw JSON and a generated Markdown summary under --output-dir
# (default: benchmark/competitive/results).

require "optparse"

REPO_ROOT = File.expand_path("../..", __dir__)
$LOAD_PATH.unshift(File.join(REPO_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(REPO_ROOT, "lib"))

require_relative "lib/runner"

options = {
  samples: 3,
  warmup: 1,
  timeout: 240,
  only: nil,
  output_dir: nil,
  argv: ARGV.dup,
}

OptionParser.new do |parser|
  parser.banner = "Usage: ruby benchmark/competitive/run.rb [options]"
  parser.on("--output-dir DIR", "Directory for latest.json and latest.md") do |dir|
    options[:output_dir] = dir
  end
  parser.on("--samples N", Integer, "Measured samples per operation (default 3)") do |n|
    options[:samples] = n
  end
  parser.on("--warmup N", Integer, "Warmup iterations per operation (default 1)") do |n|
    options[:warmup] = n
  end
  parser.on("--timeout SECONDS", Integer, "Timeout per worker job (default 240)") do |n|
    options[:timeout] = n
  end
  parser.on("--only LIST", "Comma-separated suites: xml,multilang,standards,formats,iso10303") do |list|
    options[:only] = list.split(",").map(&:strip).reject(&:empty?)
    unknown = options[:only] - (CompetitiveBench::Runner::SUITES +
                               CompetitiveBench::Runner::EXTRA_SELECTIONS)
    unless unknown.empty?
      warn "Unknown suite(s): #{unknown.join(', ')}"
      exit 2
    end
  end
  parser.on("--python PATH", "Python executable for Python lanes/competitors") do |path|
    options[:python] = path
  end
  parser.on("--node PATH", "Node executable for Node lanes/competitors") do |path|
    options[:node] = path
  end
  parser.on("--node-modules DIR", "node_modules directory for Node packages") do |dir|
    options[:node_modules] = dir
  end
  parser.on("--rust-worker PATH", "Prebuilt lutaml-bench-worker binary") do |path|
    options[:rust_worker] = path
  end
  parser.on("--build-rust", "Build the Rust worker with cargo before running") do
    options[:build_rust] = true
  end
  parser.on("--no-rust", "Skip the Rust worker even if built") do
    options[:no_rust] = true
  end
  parser.on("--quiet", "Do not print the console summary") do
    options[:quiet] = true
  end
  parser.on("--strict", "Exit non-zero when a LutaML correctness/fidelity gate fails") do
    options[:strict] = true
  end
  parser.on("--iso10303", "Measure ISO 10303 part41/SRL from existing report/log artifacts") do
    options[:iso10303] = true
  end
  parser.on("--iso10303-run-part41", "Run the ISO 10303 part41 staged build with RSS monitoring") do
    options[:iso10303_run_part41] = true
  end
  parser.on("--iso10303-run-srl", "Run the full SRL staged build with RSS monitoring") do
    options[:iso10303_run_srl] = true
  end
  parser.on("--iso10303-root DIR", "ISO 10303 SRL data tree root (or ISO10303_SRL_ROOT)") do |dir|
    options[:iso10303_root] = dir
  end
  parser.on("--iso10303-timeout SECONDS", Integer, "Timeout per ISO 10303 live build (default 1800)") do |n|
    options[:iso10303_timeout] = n
  end
  parser.on("--iso10303-workers N", Integer, "Staged workers for a live SRL build (default 1)") do |n|
    options[:iso10303_workers] = n
  end
  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit 0
  end
end.parse!

exit CompetitiveBench::Runner.new(options).run
