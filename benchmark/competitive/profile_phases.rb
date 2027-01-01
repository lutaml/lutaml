#!/usr/bin/env ruby
# frozen_string_literal: true

# Phase-level performance profiler entrypoint.
#
#   bundle exec ruby benchmark/competitive/profile_phases.rb \
#     --output-dir /tmp/lutaml-phases --samples 3
#
# Writes phase-profile.json and phase-profile.md under --output-dir.
# See benchmark/competitive/README.adoc ("Phase-level profiler") for the
# workload families, phase definitions, and evidence options.

require "optparse"

REPO_ROOT = File.expand_path("../..", __dir__)
$LOAD_PATH.unshift(File.join(REPO_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(REPO_ROOT, "lib"))

require_relative "lib/phase_profiler"

options = CompetitiveBench::PhaseProfiler.default_options
options[:argv] = ARGV.dup

OptionParser.new do |parser|
  parser.banner = "Usage: ruby benchmark/competitive/profile_phases.rb [options]"
  parser.on("--output-dir DIR", "Directory for phase-profile.json and phase-profile.md") do |dir|
    options[:output_dir] = dir
  end
  parser.on("--name NAME", "Output basename (default phase-profile)") do |name|
    options[:output_name] = name
  end
  parser.on("--samples N", Integer, "Measured samples per phase (default 3)") do |n|
    options[:samples] = n
  end
  parser.on("--warmup N", Integer, "Untimed warmup iterations per phase (default 1)") do |n|
    options[:warmup] = n
  end
  parser.on("--timeout SECONDS", Integer, "Timeout per fresh-process child (default 180)") do |n|
    options[:timeout] = n
  end
  parser.on("--only LIST", "Comma-separated families: xml,xml_clean,kv,json,yaml,toml,hash,lml,rdf (or all)") do |list|
    options[:only] = list.split(",").map(&:strip).reject(&:empty?)
  end
  parser.on("--slow", "Include large-tier workloads (excluded by default)") do
    options[:slow] = true
  end
  parser.on("--evidence", "Collect allocation sites and method call counts (untimed)") do
    options[:evidence] = true
  end
  parser.on("--evidence-large", "Also collect evidence for large-tier workloads") do
    options[:evidence_large] = true
  end
  parser.on("--no-fresh", "Skip fresh-process first-use probes") do
    options[:fresh] = false
  end
  parser.on("--load-samples N", Integer, "Samples per library-load target (default samples)") do |n|
    options[:load_samples] = n
  end
  parser.on("--no-load", "Skip library-load probes") do
    options[:load] = false
  end
  parser.on("--list", "List families, tiers, and load targets, then exit") do
    puts "Families: #{CompetitiveBench::PhaseProfiler::ALL_FAMILIES.join(', ')}"
    puts "KV families: #{CompetitiveBench::PhaseProfiler::KV_FAMILIES.join(', ')}"
    puts "Tiers: #{CompetitiveBench::PhaseProfiler::SCALE_TIERS.join(', ')} " \
         "(large requires --slow)"
    puts "Load targets:"
    CompetitiveBench::PhaseProfiler::LOAD_TARGETS.each do |label, requires|
      puts "  #{label}: #{requires.join(' ')}"
    end
    exit 0
  end
  parser.on("--quiet", "Do not print the console summary") do
    options[:quiet] = true
  end
  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit 0
  end
end.parse!

begin
  exit CompetitiveBench::PhaseProfiler.run(options)
rescue ArgumentError => e
  warn e.message
  exit 2
end
