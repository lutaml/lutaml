#!/usr/bin/env ruby
# frozen_string_literal: true

# Compatibility manifest tooling for the synchronized LutaML release train
# (lutaml/lutaml#2106).
#
# The manifest at compatibility/manifest.json is the single machine-readable
# source for the release version, supported LML contract and profile versions,
# tested runtime packages and gate revisions, known runtime boundaries, and the
# stack layers (Leptris engines, Moxml, Canon, Metaschema). This script
# validates it against its JSON Schema, the tree's own constants, the pinned
# conformance corpus index, and the documentation (runtime matrix and stack
# page); it also updates the release/runtime entries and prints workflow pins.
#
# Usage:
#   ruby scripts/release/compatibility_manifest.rb validate [--docs] [--json]
#   ruby scripts/release/compatibility_manifest.rb show release.version
#   ruby scripts/release/compatibility_manifest.rb pins
#   ruby scripts/release/compatibility_manifest.rb release-asset --out pkg/compatibility.json
#   ruby scripts/release/compatibility_manifest.rb update --release-version 0.12.75 --date 2027-01-01
#   ruby scripts/release/compatibility_manifest.rb update --runtime python --version 0.1.5 --gate-revision SHA

require "json"
require "optparse"

module Release
  module CompatibilityManifest
    ROOT = File.expand_path("../..", __dir__)
    DEFAULT_MANIFEST = File.join(ROOT, "compatibility/manifest.json")
    DEFAULT_SCHEMA = File.join(ROOT, "schema/release/compatibility.schema.json")
    DEFAULT_CORPUS_INDEX = File.join(ROOT, "spec/fixtures/lml_conformance/core/index.json")
    RUNTIME_MATRIX = File.join(ROOT, "docs/runtime-matrix.adoc")
    STACK_DOC = File.join(ROOT, "docs/_pages/stack.adoc")

    REQUIRED_RUNTIMES = %w[ruby rust python typescript wasm].freeze
    REQUIRED_LAYERS = %w[leptris yeptris teptris moxml canon metaschema].freeze
    ENGINE_LAYERS = %w[leptris yeptris teptris].freeze
    ENGINE_RUNTIMES = %w[ruby rust python typescript].freeze
    RUNTIME_ROW_MARKERS = {
      "ruby" => ["Ruby", "`lutaml` (RubyGems)"],
      "rust" => ["Rust", "`lutaml-rs` crate (`lutaml` facade)"],
      "python" => ["Python", "`lutaml` (PyPI)"],
      "typescript" => ["TypeScript / Node", "`lutaml` (npm)"],
      "wasm" => ["WASM", "`lutaml-rs` WASM binding"],
    }.freeze

    module_function

    def read_json(path)
      JSON.parse(File.read(path, encoding: "UTF-8"))
    end

    def tree_version
      source = File.read(File.join(ROOT, "lib/lutaml/model/version.rb"))
      source[/VERSION = "([^"]+)"/, 1] or raise "VERSION not found in version.rb"
    end

    def tree_constant(path, pattern)
      File.read(File.join(ROOT, path))[pattern, 1]
    end

    def tree_lml_constants
      document_version = tree_constant("lib/lutaml/model/lml/document.rb", /LML_VERSION = (\d+)/).to_i
      bundle_version = tree_constant("lib/lutaml/model/lml/bundle.rb", /BUNDLE_VERSION = (\d+)/).to_i
      plan_source = File.read(File.join(ROOT, "lib/lutaml/model/lml/plan_ir.rb"))
      ir_id = plan_source[/IR_ID = "([^"]+)"/, 1]
      ir_version = plan_source[/^\s*VERSION = (\d+)/, 1].to_i
      supported = plan_source[/SUPPORTED_VERSIONS = \[([^\]]+)\]/, 1].to_s.split(",").map { |item| item.strip.to_i }
      {
        document_version: document_version,
        bundle_version: bundle_version,
        ir_id: ir_id,
        ir_version: ir_version,
        supported_versions: supported,
      }
    end

    def validate_schema(manifest, schema_path)
      require "json_schemer"
      schema = read_json(schema_path)
      JSONSchemer.schema(schema).validate(manifest).map do |error|
        "schema #{error['data_pointer']}: #{error['error']}"
      end
    rescue LoadError
      ["json_schemer is required for schema validation; run under `bundle exec`"]
    end

    def check_release(manifest, errors)
      release = manifest.fetch("release")
      version = tree_version
      unless release["version"] == version
        errors << "release.version #{release['version']} does not match lib/lutaml/model/version.rb #{version}"
      end
      major, minor = version.split(".")[0, 2]
      expected_line = "#{major}.#{minor}.x"
      unless release["line"] == expected_line
        errors << "release.line #{release['line']} does not match #{expected_line}"
      end
      unless release["tag"] == "v#{version}"
        errors << "release.tag #{release['tag']} does not match v#{version}"
      end
      if release["tagged_on"] > manifest["generated_on"]
        errors << "release.tagged_on #{release['tagged_on']} is after generated_on #{manifest['generated_on']}"
      end
    end

    def check_contract(manifest, index, errors)
      contract = manifest.fetch("contract")
      constants = tree_lml_constants
      unless contract["lml_document_versions"].include?(constants[:document_version])
        errors << "contract.lml_document_versions omits LML document version #{constants[:document_version]}"
      end
      unless contract["lml_document_versions"].include?(2)
        errors << "contract.lml_document_versions omits the portable v2 document version"
      end
      unless contract["lml_bundle_versions"].include?(constants[:bundle_version])
        errors << "contract.lml_bundle_versions omits bundle version #{constants[:bundle_version]}"
      end
      unless contract["plan_ir"]["name"] == constants[:ir_id]
        errors << "contract.plan_ir.name #{contract['plan_ir']['name']} does not match #{constants[:ir_id]}"
      end
      unless contract["plan_ir"]["versions"] == constants[:supported_versions] &&
          contract["plan_ir"]["versions"].include?(constants[:ir_version])
        errors << "contract.plan_ir.versions #{contract['plan_ir']['versions']} does not match " \
                  "PlanIR::SUPPORTED_VERSIONS #{constants[:supported_versions]}"
      end
      unless contract["artifact_manifest_versions"].include?(1)
        errors << "contract.artifact_manifest_versions omits artifact manifest version 1"
      end
      unless contract["replay_corpus_versions"].include?(index["corpus"])
        errors << "contract.replay_corpus_versions omits corpus version #{index['corpus']}"
      end
      unless contract["xml_canon_profile"] == index["xml_canon_profile"]
        errors << "contract.xml_canon_profile #{contract['xml_canon_profile']} does not match " \
                  "corpus #{index['xml_canon_profile']}"
      end
      index_data_profiles = index["cases"].map { |item| item["data_profile"] }.uniq.sort
      unless contract["data_profiles"].sort == index_data_profiles
        errors << "contract.data_profiles #{contract['data_profiles'].sort} does not match " \
                  "corpus data profiles #{index_data_profiles}"
      end
    end

    def check_profiles(manifest, index, errors)
      cases = index["cases"].to_h { |item| [item["id"], item] }
      profiles = manifest.fetch("profiles")
      ids = profiles.map { |profile| profile["id"] }
      errors << "profiles has duplicate ids #{ids.tally.select { |_, n| n > 1 }.keys}" unless ids.uniq == ids
      by_id = profiles.to_h { |profile| [profile["id"], profile] }

      index["profiles"].each do |id, entry|
        profile = by_id[id]
        unless profile
          errors << "profiles omits corpus profile #{id}"
          next
        end
        expected_cases = entry["required_case_ids"].sort
        unless profile["required_case_ids"].sort == expected_cases
          errors << "profile #{id} required_case_ids #{profile['required_case_ids'].sort} " \
                    "do not match corpus #{expected_cases}"
        end
        expected_modes = expected_cases.map { |case_id| cases.dig(case_id, "comparison") }.uniq.sort
        unless profile["comparison_modes"].sort == expected_modes
          errors << "profile #{id} comparison_modes #{profile['comparison_modes'].sort} " \
                    "do not match corpus #{expected_modes}"
        end
      end

      index["target_profiles"].each do |runtime, profile_ids|
        runtime_id = runtime == "ts" ? "typescript" : runtime
        profile_ids.each do |profile_id|
          profile = by_id[profile_id]
          next unless profile
          next if profile["target_runtimes"].include?(runtime_id)

          errors << "profile #{profile_id} target_runtimes omits #{runtime_id} from corpus target_profiles"
        end
      end

      profiles.each do |profile|
        id = profile["id"]
        profile["required_case_ids"].each do |case_id|
          item = cases[case_id]
          unless item
            errors << "profile #{id} requires unknown case #{case_id}"
            next
          end
          next if profile["comparison_modes"].include?(item["comparison"])

          errors << "profile #{id} comparison_modes omits #{item['comparison']} required by case #{case_id}"
        end
        if profile["kind"] == "tree" && profile["comparison_modes"] != ["xml_tree"]
          errors << "tree profile #{id} must use only the xml_tree comparison mode"
        end
      end
    end

    def check_runtimes(manifest, errors)
      contract = manifest.fetch("contract")
      profile_ids = manifest["profiles"].map { |profile| profile["id"] }
      runtimes = manifest.fetch("runtimes")
      ids = runtimes.map { |runtime| runtime["id"] }
      errors << "runtimes has duplicate ids #{ids.tally.select { |_, n| n > 1 }.keys}" unless ids.uniq == ids
      (REQUIRED_RUNTIMES - ids).each { |id| errors << "runtimes omits required runtime #{id}" }

      report_ids = runtimes.map { |runtime| runtime["report_id"] }
      if report_ids.uniq.length != report_ids.length
        errors << "runtimes has duplicate report_id values #{report_ids.tally.select { |_, n| n > 1 }.keys}"
      end
      conformance_reports = manifest.dig("conformance", "required_reports").sort
      unless conformance_reports == report_ids.sort
        errors << "conformance.required_reports #{conformance_reports} does not match runtime report ids #{report_ids.sort}"
      end

      runtimes.each do |runtime|
        id = runtime["id"]
        (runtime["supported_profiles"] - profile_ids).each do |profile_id|
          errors << "runtime #{id} supports unknown profile #{profile_id}"
        end
        lml = runtime["supported_lml"]
        check_subset(errors, "runtime #{id} supported_lml.documents", lml["documents"], contract["lml_document_versions"])
        check_subset(errors, "runtime #{id} supported_lml.bundles", lml["bundles"], contract["lml_bundle_versions"])
        check_subset(errors, "runtime #{id} supported_lml.plan_ir", lml["plan_ir"], contract["plan_ir"]["versions"])
        check_subset(errors, "runtime #{id} supported_lml.artifact_manifests", lml["artifact_manifests"],
                     contract["artifact_manifest_versions"])
        if id == "ruby" && runtime["version"] != manifest.dig("release", "version")
          errors << "runtime ruby version #{runtime['version']} does not match release.version"
        end
        if runtime["registry"] != "rubygems" && runtime["gate_revision"].to_s !~ /\A[0-9a-f]{40}\z/
          errors << "runtime #{id} must pin a 40-character gate_revision"
        end
      end
    end

    def check_subset(errors, label, actual, allowed)
      (actual - allowed).each do |value|
        errors << "#{label} includes unsupported version #{value}"
      end
    end

    def check_conformance(manifest, errors)
      conformance = manifest.fetch("conformance")
      workflow = File.join(ROOT, conformance["gate_workflow"])
      errors << "conformance.gate_workflow #{conformance['gate_workflow']} not found" unless File.file?(workflow)
      script = File.join(ROOT, conformance["gate_script"])
      errors << "conformance.gate_script #{conformance['gate_script']} not found" unless File.file?(script)
      conformance["corpus_packages"].each do |package|
        dir = File.join(ROOT, "spec/fixtures/lml_conformance", package)
        errors << "conformance corpus package #{package} not found at #{dir}" unless File.directory?(dir)
      end
    end

    def check_stack(manifest, errors)
      layers = manifest.fetch("stack")
      ids = layers.map { |layer| layer["id"] }
      errors << "stack has duplicate ids #{ids.tally.select { |_, n| n > 1 }.keys}" unless ids.uniq == ids
      (REQUIRED_LAYERS - ids).each { |id| errors << "stack omits required layer #{id}" }
      layers.each do |layer|
        id = layer["id"]
        runtimes = layer["packages"].map { |pkg| pkg["runtime"] }
        if runtimes.uniq.length != runtimes.length
          errors << "stack layer #{id} has duplicate packages for #{runtimes.tally.select { |_, n| n > 1 }.keys}"
        end
        next unless ENGINE_LAYERS.include?(id)

        (ENGINE_RUNTIMES - runtimes).each do |runtime|
          errors << "stack engine #{id} omits the #{runtime} package"
        end
      end
    end

    def check_policy(manifest, errors)
      policy = manifest.fetch("policy")
      document = File.join(ROOT, policy["document"])
      unless File.file?(document)
        errors << "policy.document #{policy['document']} not found"
        return
      end
      path, anchor = policy["checklist"].split("#", 2)
      checklist = File.join(ROOT, path)
      errors << "policy.checklist #{policy['checklist']} file not found" unless File.file?(checklist)
      return unless anchor && File.file?(checklist)

      unless File.read(checklist).include?("[##{anchor}]")
        errors << "policy.checklist anchor ##{anchor} not found in #{path}"
      end
    end

    def matrix_rows(text)
      rows = []
      current = []
      in_table = false
      text.each_line do |line|
        stripped = line.strip
        if stripped == "|==="
          current = []
          in_table = !in_table
          next
        end
        next unless in_table
        next if stripped.empty?

        next unless stripped.start_with?("|")

        stripped.split("|").drop(1).each do |cell|
          current << cell.strip
          next unless current.length == 4

          rows << current
          current = []
        end
      end
      rows
    end

    def runtime_row(text, runtime)
      markers = RUNTIME_ROW_MARKERS.fetch(runtime["id"])
      matrix_rows(text).find do |row|
        row.length == 4 &&
          markers.all? { |marker| row[0].include?(marker) || row[1].include?(marker) }
      end
    end

    def docs_errors(manifest)
      errors = []
      unless File.file?(RUNTIME_MATRIX)
        return ["docs/runtime-matrix.adoc not found"]
      end

      matrix = File.read(RUNTIME_MATRIX)
      manifest.fetch("runtimes").each do |runtime|
        row = runtime_row(matrix, runtime)
        unless row
          errors << "docs/runtime-matrix.adoc has no row for runtime #{runtime['id']}"
          next
        end
        version_cell = row[2]
        id = runtime["id"]
        valid = case id
                when "ruby", "python", "typescript"
                  version_cell.include?("current release #{runtime['version']}")
                when "rust"
                  version_cell.include?(runtime["version"]) && version_cell.include?("current release")
                when "wasm"
                  version_cell.include?("lutaml-rs #{runtime['version']}")
                else
                  true
                end
        next if valid

        errors << "docs/runtime-matrix.adoc #{id} row (#{version_cell}) does not state #{runtime['version']}"
      end

      unless File.file?(STACK_DOC)
        errors << "docs/_pages/stack.adoc not found"
        return errors
      end
      stack = File.read(STACK_DOC)
      manifest.fetch("runtimes").each do |runtime|
        unless stack.include?("`#{runtime['package']}`")
          errors << "docs/_pages/stack.adoc does not name the #{runtime['id']} package `#{runtime['package']}`"
        end
      end
      manifest.fetch("stack").each do |layer|
        unless stack.include?(layer["repository"])
          errors << "docs/_pages/stack.adoc does not link #{layer['id']} repository #{layer['repository']}"
        end
        layer["packages"].each do |pkg|
          unless stack.include?(pkg["version"])
            errors << "docs/_pages/stack.adoc does not state #{layer['id']} #{pkg['runtime']} version #{pkg['version']}"
          end
          unless stack.include?(pkg["name"])
            errors << "docs/_pages/stack.adoc does not name package #{pkg['name']}"
          end
        end
      end
      errors
    end

    def validate(manifest_path:, schema_path:, corpus_index:, docs:)
      errors = []
      manifest = read_json(manifest_path)
      schema_errors = validate_schema(manifest, schema_path)
      errors.concat(schema_errors)
      if schema_errors.empty?
        index = read_json(corpus_index)
        check_release(manifest, errors)
        check_contract(manifest, index, errors)
        check_profiles(manifest, index, errors)
        check_runtimes(manifest, errors)
        check_conformance(manifest, errors)
        check_stack(manifest, errors)
        check_policy(manifest, errors)
      end
      errors.concat(docs_errors(manifest)) if docs
      errors
    end

    def dig_path(manifest, path)
      path.split(".").reduce(manifest) do |current, segment|
        if current.is_a?(Array)
          if segment.match?(/\A\d+\z/)
            current[segment.to_i]
          else
            current.find { |item| item.is_a?(Hash) && item["id"] == segment }
          end
        else
          current[segment]
        end
      end
    end

    def pins(manifest_path:)
      manifest = read_json(manifest_path)
      runtimes = manifest["runtimes"].to_h { |runtime| [runtime["id"], runtime] }
      {
        "version" => manifest.dig("release", "version"),
        "testsuite_revision" => manifest.dig("conformance", "testsuite_revision"),
        "lutaml_rs_revision" => runtimes.dig("rust", "gate_revision"),
        "lutaml_py_revision" => runtimes.dig("python", "gate_revision"),
        "lutaml_ts_revision" => runtimes.dig("typescript", "gate_revision"),
      }
    end

    def update_release(manifest_path:, version:, date:, matrix_path: RUNTIME_MATRIX, stack_path: STACK_DOC)
      raise ArgumentError, "version must be MAJOR.MINOR.PATCH" unless version.match?(/\A\d+\.\d+\.\d+([.-][0-9A-Za-z.-]+)?\z/)

      manifest = read_json(manifest_path)
      old_version = manifest.dig("release", "version")
      old_line = manifest.dig("release", "line")
      major, minor = version.split(".")[0, 2]
      new_line = "#{major}.#{minor}.x"
      manifest["release"]["version"] = version
      manifest["release"]["tag"] = "v#{version}"
      manifest["release"]["line"] = new_line
      manifest["release"]["tagged_on"] = date unless date.nil?
      manifest["generated_on"] = date unless date.nil?
      ruby = manifest["runtimes"].find { |runtime| runtime["id"] == "ruby" }
      ruby["version"] = version
      write_json(manifest_path, manifest)

      if File.file?(matrix_path)
        matrix = File.read(matrix_path)
        matrix = matrix.gsub("#{old_line} (current release #{old_version})",
                             "#{new_line} (current release #{version})")
        File.write(matrix_path, matrix)
      end
      if File.file?(stack_path) && old_line != new_line
        stack = File.read(stack_path)
        stack = stack.gsub("`#{old_line}`", "`#{new_line}`")
        File.write(stack_path, stack)
      end
      puts "updated release version #{old_version} -> #{version}"
    end

    def update_runtime(manifest_path:, runtime_id:, version:, gate_revision:, date:,
                       matrix_path: RUNTIME_MATRIX)
      manifest = read_json(manifest_path)
      runtime = manifest["runtimes"].find { |item| item["id"] == runtime_id }
      raise ArgumentError, "unknown runtime #{runtime_id}" unless runtime
      raise ArgumentError, "version is required" if version.nil?

      old_version = runtime["version"]
      runtime["version"] = version
      runtime["gate_revision"] = gate_revision if gate_revision
      manifest["generated_on"] = date unless date.nil?
      write_json(manifest_path, manifest)

      if File.file?(matrix_path)
        matrix = File.read(matrix_path)
        updated = replace_runtime_marker(matrix, runtime_id, old_version, version)
        File.write(matrix_path, updated) if updated != matrix
      end
      puts "updated runtime #{runtime_id} #{old_version} -> #{version}"
    end

    def replace_runtime_marker(text, runtime_id, old_version, new_version)
      case runtime_id
      when "ruby", "python", "typescript"
        text.sub("current release #{old_version}", "current release #{new_version}")
      when "rust"
        text.sub("| #{old_version} (current release", "| #{new_version} (current release")
      when "wasm"
        text.sub("with lutaml-rs #{old_version}", "with lutaml-rs #{new_version}")
      else
        text
      end
    end

    def write_json(path, object)
      File.write(path, "#{JSON.pretty_generate(object)}\n")
    end

    def release_asset(manifest_path:, out_path:, version:)
      manifest = read_json(manifest_path)
      if version
        manifest["release"]["version"] = version
        manifest["release"]["tag"] = "v#{version}"
      end
      File.write(out_path, "#{JSON.pretty_generate(manifest)}\n")
      puts "wrote #{out_path}"
    end

    def parse_options(argv)
      command = argv.first && !argv.first.start_with?("-") ? argv.shift : "validate"
      options = {
        manifest: DEFAULT_MANIFEST,
        schema: DEFAULT_SCHEMA,
        corpus_index: DEFAULT_CORPUS_INDEX,
        docs: false,
        json: false,
      }
      parser = OptionParser.new do |cli|
        cli.banner = "Usage: compatibility_manifest.rb COMMAND [options]"
        cli.on("--manifest PATH") { |value| options[:manifest] = value }
        cli.on("--schema PATH") { |value| options[:schema] = value }
        cli.on("--corpus-index PATH") { |value| options[:corpus_index] = value }
        cli.on("--docs") { options[:docs] = true }
        cli.on("--json") { options[:json] = true }
        cli.on("--release-version VERSION") { |value| options[:release_version] = value }
        cli.on("--runtime ID") { |value| options[:runtime] = value }
        cli.on("--version VERSION") { |value| options[:version] = value }
        cli.on("--gate-revision SHA") { |value| options[:gate_revision] = value }
        cli.on("--date DATE") { |value| options[:date] = value }
        cli.on("--out PATH") { |value| options[:out] = value }
      end
      rest = parser.parse(argv)
      [command, options, rest]
    rescue OptionParser::ParseError => e
      warn e.message
      exit 2
    end

    def run(argv)
      command, options, rest = parse_options(argv)
      case command
      when "validate"
        errors = validate(manifest_path: options[:manifest], schema_path: options[:schema],
                          corpus_index: options[:corpus_index], docs: options[:docs])
        if options[:json]
          puts JSON.generate("valid" => errors.empty?, "errors" => errors)
        elsif errors.empty?
          puts "compatibility manifest OK"
        end
        errors.each { |error| warn "ERROR: #{error}" }
        errors.empty? ? 0 : 1
      when "show"
        value = dig_path(read_json(options[:manifest]), rest.first.to_s)
        puts value.is_a?(String) ? value : JSON.generate(value)
        0
      when "pins"
        pins(manifest_path: options[:manifest]).each { |key, value| puts "#{key}=#{value}" }
        0
      when "release-asset"
        raise OptionParser::MissingArgument, "--out" unless options[:out]

        release_asset(manifest_path: options[:manifest], out_path: options[:out], version: options[:version])
        0
      when "update"
        date = options[:date] || Time.now.utc.strftime("%Y-%m-%d")
        if options[:release_version]
          update_release(manifest_path: options[:manifest], version: options[:release_version], date: date)
        elsif options[:runtime]
          update_runtime(manifest_path: options[:manifest], runtime_id: options[:runtime],
                         version: options[:version], gate_revision: options[:gate_revision], date: date)
        else
          raise OptionParser::MissingArgument, "--release-version or --runtime"
        end
        0
      else
        warn "unknown command #{command}"
        2
      end
    rescue ArgumentError, OptionParser::ParseError, KeyError, Errno::ENOENT, JSON::ParserError => e
      warn "ERROR: #{e.message}"
      1
    end
  end
end

exit(Release::CompatibilityManifest.run(ARGV)) if $PROGRAM_NAME == __FILE__
