#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-runtime release-train gate (lutaml/lutaml#2106).
#
# Runs the checks a lutaml release must pass before publishing and writes a
# machine-readable gate report (pkg/release-gate-report.json in the workflow):
#
#   * compatibility manifest validation (schema, tree facts, corpus index,
#     runtime matrix and stack documentation);
#   * LML conformance corpus replay (core, preservation and, when an
#     inventory checkout is supplied, parity) plus the LML contract specs;
#   * clean-install smoke of a built gem artifact (scripts/release/install_smoke.sh);
#   * cross-runtime runner reports (ruby, rust, python, typescript, node-wasm)
#     collected as JSON files with {"runtime", "version", "checks", "status"}.
#
# Usage:
#   bundle exec ruby scripts/release/release_gate.rb \
#     --corpus \
#     --parity-inventory .lutaml-rs \
#     --installed-gem-smoke pkg/lutaml-0.12.74-x86_64-linux-gnu.gem \
#     --reports pkg/runtime-reports \
#     --report-out pkg/release-gate-report.json

require "json"
require "open3"
require "optparse"
require "rbconfig"
require_relative "compatibility_manifest"

module Release
  module ReleaseGate
    ROOT = File.expand_path("../..", __dir__)
    CONFORMANCE_SPECS = %w[
      spec/lutaml/model/lml_conformance_spec.rb
      spec/lutaml/model/lml_preservation_spec.rb
      spec/lutaml/model/lml_document_spec.rb
      spec/lutaml/model/lml_plan_ir_spec.rb
      spec/lutaml/model/lml_artifact_verifier_spec.rb
      spec/lutaml/model/lml_parity_corpus_spec.rb
      spec/lml/lutaml/lml/transfer_schema_spec.rb
    ].freeze
    RSPEC_RUNNER = "RSpec.configure { |config| config.fail_if_no_examples = true }; " \
                   "exit RSpec::Core::Runner.run(ARGV)"

    module_function

    def run_command?(name, command, checks, chdir: ROOT)
      stdout, stderr, status = Open3.capture3(*command, chdir: chdir)
      if status.success?
        last_line = stdout.lines.map(&:strip).reject(&:empty?).last
        checks << { "name" => name, "status" => "pass", "detail" => last_line.to_s[0, 300] }
        puts "PASS #{name}"
      else
        detail = [stdout, stderr].join("\n").lines.map(&:strip).reject(&:empty?).last(10).join("\n")
        checks << { "name" => name, "status" => "fail", "detail" => detail[0, 2000] }
        warn "FAIL #{name}\n#{detail}"
      end
      status.success?
    end

    def corpus_checks(inventory, checks)
      ok = true
      ok &= run_command?("lml_core_corpus_check",
                        [RbConfig.ruby, "scripts/lml/export_conformance.rb", "--check"], checks)
      ok &= run_command?("lml_preservation_corpus_check",
                        [RbConfig.ruby, "scripts/lml/export_preservation.rb", "--check"], checks)
      if inventory
        ok &= run_command?("lml_parity_corpus_check",
                          [RbConfig.ruby, "scripts/lml/export_parity_corpus.rb",
                           "--check", "--inventory", inventory], checks)
      else
        checks << {
          "name" => "lml_parity_corpus_check",
          "status" => "skipped",
          "detail" => "supply --parity-inventory PATH (a lutaml-rs checkout) to replay the parity corpus",
        }
      end
      ok &= run_command?("lml_contract_specs",
                        [RbConfig.ruby, "-rrspec/core", "-e", RSPEC_RUNNER, "--", *CONFORMANCE_SPECS],
                        checks)
      ok
    end

    def smoke_check?(gem_file, version, checks)
      command = ["bash", File.join(ROOT, "scripts/release/install_smoke.sh"), gem_file]
      command << version if version
      run_command?("clean_install_smoke", command, checks)
    end

    def load_reports(directory)
      Dir.glob(File.join(directory, "*.json")).map do |path|
        report = JSON.parse(File.read(path, encoding: "UTF-8"))
        report.merge("source" => File.basename(path))
      rescue JSON::ParserError => e
        { "runtime" => File.basename(path), "status" => "invalid", "error" => e.message }
      end
    end

    def verify_reports(directory, required_reports, checks)
      reports = load_reports(directory)
      by_runtime = reports.group_by { |report| report["runtime"] }
      ok = true
      required_reports.each do |runtime|
        matches = by_runtime.fetch(runtime, [])
        if matches.length != 1
          ok = false
          detail = if matches.empty?
                     "missing runner report for #{runtime}"
                   else
                     "duplicate runner reports for #{runtime}"
                   end
          warn "FAIL runtime_report_#{runtime}: #{detail}"
          checks << {
            "name" => "runtime_report_#{runtime}",
            "status" => "fail",
            "detail" => detail,
          }
          next
        end
        report = matches.first
        valid = report["status"] == "PASS" && report["checks"].is_a?(Integer) && report["checks"].positive?
        ok &&= valid
        checks << {
          "name" => "runtime_report_#{runtime}",
          "status" => valid ? "pass" : "fail",
          "detail" => "version=#{report['version']} checks=#{report['checks']} " \
                      "source=#{report['source']} status=#{report['status']}",
        }
      end
      [ok, reports]
    end

    def run(argv)
      options = { manifest: Release::CompatibilityManifest::DEFAULT_MANIFEST, checks_report: [] }
      parser = OptionParser.new do |cli|
        cli.banner = "Usage: release_gate.rb [options]"
        cli.on("--manifest PATH") { |value| options[:manifest] = value }
        cli.on("--corpus") { options[:corpus] = true }
        cli.on("--no-docs") { options[:no_docs] = true }
        cli.on("--parity-inventory PATH") { |value| options[:inventory] = value }
        cli.on("--installed-gem-smoke GEM_FILE") { |value| options[:gem_file] = value }
        cli.on("--reports DIR") { |value| options[:reports] = value }
        cli.on("--report-out FILE") { |value| options[:report_out] = value }
        cli.on("--version VERSION") { |value| options[:version] = value }
      end
      parser.parse!(argv)

      checks = []
      ok = true

      manifest_errors = Release::CompatibilityManifest.validate(
        manifest_path: options[:manifest],
        schema_path: Release::CompatibilityManifest::DEFAULT_SCHEMA,
        corpus_index: Release::CompatibilityManifest::DEFAULT_CORPUS_INDEX,
        docs: !options[:no_docs],
      )
      manifest = Release::CompatibilityManifest.read_json(options[:manifest])
      if options[:version] && manifest.dig("release", "version") != options[:version]
        manifest_errors << "manifest release.version #{manifest.dig('release', 'version')} " \
                           "does not match expected #{options[:version]}"
      end
      if manifest_errors.empty?
        checks << { "name" => "compatibility_manifest", "status" => "pass",
                    "detail" => "manifest #{manifest.dig('release', 'version')} valid" }
        puts "PASS compatibility_manifest"
      else
        ok = false
        manifest_errors.each { |error| warn "FAIL compatibility_manifest: #{error}" }
        checks << { "name" => "compatibility_manifest", "status" => "fail",
                    "detail" => manifest_errors.join("; ")[0, 2000] }
      end

      ok &= corpus_checks(options[:inventory], checks) if options[:corpus]
      ok &= smoke_check?(options[:gem_file], options[:version], checks) if options[:gem_file]

      runtime_reports = []
      if options[:reports]
        reports_ok, runtime_reports = verify_reports(
          options[:reports], manifest.fetch("conformance").fetch("required_reports"), checks
        )
        ok &&= reports_ok
        runtime_reports.each do |report|
          line = "runtime #{report['runtime']}: #{report['status']} (version #{report['version']}, " \
                 "#{report['checks']} checks)"
          puts(report["status"] == "PASS" ? "PASS #{line}" : "FAIL #{line}")
        end
      end

      result = {
        "gate" => "lutaml-release-train",
        "status" => ok ? "pass" : "fail",
        "manifest_version" => manifest["manifest_version"],
        "release" => manifest["release"],
        "contract" => manifest["contract"],
        "profiles" => manifest["profiles"].map { |profile| profile["id"] },
        "checks" => checks,
        "runtime_reports" => runtime_reports,
      }
      if options[:report_out]
        File.write(options[:report_out], "#{JSON.pretty_generate(result)}\n")
        puts "wrote #{options[:report_out]}"
      end
      puts "release gate #{ok ? 'PASSED' : 'FAILED'}"
      ok ? 0 : 1
    rescue OptionParser::ParseError, KeyError, Errno::ENOENT, JSON::ParserError => e
      warn "ERROR: #{e.message}"
      1
    end
  end
end

exit(Release::ReleaseGate.run(ARGV)) if $PROGRAM_NAME == __FILE__
