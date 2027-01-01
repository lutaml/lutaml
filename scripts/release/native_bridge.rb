#!/usr/bin/env ruby
# frozen_string_literal: true

# Native-bridge manifest tooling for the bundled Ruby native extension
# (lutaml/lutaml#2141).
#
# The machine-readable matrix at compatibility/native-bridge.json pins the
# extension package, the published lutaml-rs crate, Magnus/rb-sys versions,
# shipped/optional/planned capabilities and lanes, and the documented commands
# that exercise them. It is validated against its schema, ext Cargo.toml and
# Cargo.lock, lib/lutaml/native.rb and docs/native-seam.adoc.
#
# Usage:
#   ruby scripts/release/native_bridge.rb validate [--docs] [--json]
#   ruby scripts/release/native_bridge.rb pins
#   ruby -Ilib scripts/release/native_bridge.rb report --out native-bridge-report.json

require "json"
require "optparse"
require "rbconfig"

module Release
  module NativeBridge
    ROOT = File.expand_path("../..", __dir__)
    DEFAULT_MANIFEST = File.join(ROOT, "compatibility/native-bridge.json")
    DEFAULT_SCHEMA = File.join(ROOT, "schema/release/native-bridge.schema.json")
    NATIVE_SEAM = "lib/lutaml/native.rb"

    module_function

    def read_json(path)
      JSON.parse(File.read(path, encoding: "UTF-8"))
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

    def check_matrix(manifest, errors)
      capabilities = manifest.fetch("capabilities")
      atoms = capabilities.map { |capability| capability["atom"] }
      duplicates = atoms.tally.select { |_, count| count > 1 }.keys
      errors << "capabilities has duplicate atoms #{duplicates}" unless duplicates.empty?

      by_atom = capabilities.to_h { |capability| [capability["atom"], capability] }
      shipped = capabilities.select { |capability| capability["status"] == "shipped" }
        .map { |capability| capability["atom"] }.sort
      required = manifest.dig("checks", "shipped_capabilities").sort
      unless shipped == required
        errors << "checks.shipped_capabilities #{required} does not match shipped capabilities #{shipped}"
      end

      capabilities.each do |capability|
        next unless capability["status"] == "planned"

        errors << "planned capability #{capability['atom']} must reference a lutaml issue" if capability["issue"].nil?
      end

      lane_ids = manifest.fetch("lanes").map { |lane| lane["id"] }
      duplicate_lanes = lane_ids.tally.select { |_, count| count > 1 }.keys
      errors << "lanes has duplicate ids #{duplicate_lanes}" unless duplicate_lanes.empty?

      manifest.fetch("lanes").each do |lane|
        lane.fetch("capabilities").each do |atom|
          next if by_atom.key?(atom)

          errors << "lane #{lane['id']} references unknown capability #{atom}"
        end
      end

      capabilities.each do |capability|
        next if capability["lane"] == "host_callbacks"
        next if lane_ids.include?(capability["lane"])

        errors << "capability #{capability['atom']} references unknown lane #{capability['lane']}"
      end

      unless manifest.dig("checks", "minimum_extension_version") ==
          manifest.dig("extension", "minimum_extension_version")
        errors << "checks.minimum_extension_version does not match extension.minimum_extension_version"
      end
    end

    def check_cargo(ext, root, errors)
      cargo_path = File.join(root, ext.fetch("cargo_toml"))
      lock_path = File.join(root, ext.fetch("cargo_lock"))
      cargo = File.read(cargo_path, encoding: "UTF-8")
      lock = File.read(lock_path, encoding: "UTF-8")

      package_name = cargo[/^name = "([^"]+)"/, 1]
      package_version = cargo[/^version = "([^"]+)"/, 1]
      errors << "Cargo.toml package #{package_name} does not match #{ext['package']}" unless package_name == ext["package"]
      errors << "Cargo.toml version #{package_version} does not match #{ext['version']}" unless package_version == ext["version"]

      crate_versions = cargo.scan(/^lutaml-rs\s*=\s*\{\s*version\s*=\s*"=([^"]+)"/).flatten.uniq
      if crate_versions != [ext["crate_version"]]
        errors << "Cargo.toml lutaml-rs dependency versions #{crate_versions} do not match #{ext['crate_version']}"
      end
      magnus = cargo[/^magnus\s*=\s*"=([^"]+)"/, 1] ||
        cargo[/^magnus\s*=\s*\{\s*version\s*=\s*"=([^"]+)"/, 1]
      errors << "Cargo.toml magnus version #{magnus} does not match #{ext['magnus_version']}" unless magnus == ext["magnus_version"]
      rb_sys = cargo[/^rb-sys\s*=\s*\{\s*version\s*=\s*"=([^"]+)"/, 1]
      errors << "Cargo.toml rb-sys version #{rb_sys} does not match #{ext['rb_sys_version']}" unless rb_sys == ext["rb_sys_version"]

      ext.fetch("optional_features").each do |feature|
        errors << "Cargo.toml omits optional feature #{feature}" unless cargo.match?(/^#{Regexp.escape(feature)}\s*=/)
      end

      default_match = cargo.match(/^default\s*=\s*\[([^\]]*)\]/m)
      declared_default = default_match ? default_match[1].scan(/"([^"]+)"/).flatten : []
      if (ext["default_features"] || []).sort != declared_default.sort
        errors << "Cargo.toml default features #{declared_default} do not match #{ext['default_features']}"
      end
      ext.fetch("default_features").each do |feature|
        errors << "Cargo.toml omits default feature #{feature}" unless cargo.match?(/^#{Regexp.escape(feature)}\s*=/)
      end

      lock_packages = lock.scan(/\[\[package\]\]\n(.*?)(?=\n\[\[package\]\]|\z)/m).map do |(block)|
        [block[/^name = "([^"]+)"/, 1], block[/^version = "([^"]+)"/, 1]]
      end
      lock_versions = ->(name) { lock_packages.select { |pkg_name, _| pkg_name == name }.map(&:last) }
      expected_lock = {
        ext["crate"] => ext["crate_version"],
        ext["package"] => ext["version"],
        "magnus" => ext["magnus_version"],
        "rb-sys" => ext["rb_sys_version"],
      }
      expected_lock.each do |name, version|
        actual = lock_versions.call(name)
        errors << "Cargo.lock #{name} versions #{actual} do not match #{version}" unless actual == [version]
      end

      seam_path = File.join(root, ext.fetch("ruby_seam"))
      seam = File.read(seam_path, encoding: "UTF-8")
      minimum = seam[/MIN_NATIVE_VERSION = "([^"]+)"/, 1]
      unless minimum == ext["minimum_extension_version"]
        errors << "native seam MIN_NATIVE_VERSION #{minimum} does not match #{ext['minimum_extension_version']}"
      end
      errors
    end

    def check_docs(ext, manifest, root, errors)
      path = File.join(root, ext.fetch("docs"))
      text = File.read(path, encoding: "UTF-8")
      required = [
        "compatibility/native-bridge.json",
        "`#{ext['crate']}` #{ext['crate_version']}",
        "`magnus` #{ext['magnus_version']}",
        "`rb-sys` #{ext['rb_sys_version']}",
      ]
      required.each do |marker|
        errors << "#{ext['docs']} omits native-bridge marker #{marker.inspect}" unless text.include?(marker)
      end
      manifest.dig("checks", "documented_commands").each do |command|
        errors << "#{ext['docs']} omits documented command #{command.inspect}" unless text.include?(command)
      end
      errors
    end

    def validate(manifest_path: DEFAULT_MANIFEST, schema_path: DEFAULT_SCHEMA,
                 docs: true, root: ROOT)
      manifest = read_json(manifest_path)
      errors = validate_schema(manifest, schema_path)
      ext = manifest.fetch("extension")
      check_matrix(manifest, errors)
      check_cargo(ext, root, errors)
      check_docs(ext, manifest, root, errors) if docs
      errors
    end

    def pins(manifest_path: DEFAULT_MANIFEST)
      ext = read_json(manifest_path).fetch("extension")
      {
        "extension_package" => ext["package"],
        "extension_version" => ext["version"],
        "crate_version" => ext["crate_version"],
        "magnus_version" => ext["magnus_version"],
        "rb_sys_version" => ext["rb_sys_version"],
        "minimum_extension_version" => ext["minimum_extension_version"],
      }
    end

    def emit_report(manifest_path: DEFAULT_MANIFEST, out_path: nil)
      manifest = read_json(manifest_path)
      ext = manifest.fetch("extension")
      require "lutaml/model"
      advertised = begin
        Lutaml::Native.extension_loaded? ? Lutaml::Native.native_capabilities.map(&:to_s).sort : []
      rescue StandardError
        []
      end
      loaded = begin
        Lutaml::Native.extension_loaded?
      rescue StandardError
        false
      end
      extension_version = loaded ? Lutaml::Native.extension_version : nil
      expected = manifest.dig("checks", "shipped_capabilities").sort
      missing = expected - advertised
      version_matches = extension_version == ext["version"]
      status = loaded && missing.empty? && version_matches ? "pass" : "fail"
      payload = {
        "bridge_manifest_version" => manifest["manifest_version"],
        "generated_on" => manifest["generated_on"],
        "ruby_version" => RUBY_VERSION,
        "platform" => RbConfig::CONFIG["host_os"],
        "extension_loaded" => loaded,
        "extension_version" => extension_version,
        "expected_extension_version" => ext["version"],
        "version_matches" => version_matches,
        "advertised_capabilities" => advertised,
        "expected_shipped_capabilities" => expected,
        "missing_capabilities" => missing,
        "status" => status,
      }
      text = JSON.pretty_generate(payload)
      File.write(out_path, "#{text}\n") if out_path
      puts text
      payload
    end

    def run(argv)
      args = argv.dup
      command = args.shift || "validate"
      case command
      when "validate"
        options = { docs: false, manifest: DEFAULT_MANIFEST, schema: DEFAULT_SCHEMA, json: false }
        OptionParser.new do |cli|
          cli.on("--docs") { options[:docs] = true }
          cli.on("--manifest PATH") { |value| options[:manifest] = value }
          cli.on("--schema PATH") { |value| options[:schema] = value }
          cli.on("--json") { options[:json] = true }
        end.parse!(args)
        errors = validate(manifest_path: options[:manifest], schema_path: options[:schema], docs: options[:docs])
        if options[:json]
          puts JSON.generate("valid" => errors.empty?, "errors" => errors)
        elsif errors.empty?
          puts "native bridge manifest OK"
        else
          errors.each { |error| warn "FAIL: #{error}" }
        end
        errors.empty? ? 0 : 1
      when "pins"
        pins.each { |key, value| puts "#{key}=#{value}" }
        0
      when "report"
        out_path = nil
        OptionParser.new do |cli|
          cli.on("--out PATH") { |value| out_path = value }
          cli.on("--manifest PATH") { |value| @manifest_override = value }
        end.parse!(args)
        payload = emit_report(manifest_path: @manifest_override || DEFAULT_MANIFEST,
                              out_path: out_path)
        payload["status"] == "pass" ? 0 : 1
      else
        warn "usage: native_bridge.rb validate|pins|report [options]"
        2
      end
    end
  end
end

exit(Release::NativeBridge.run(ARGV)) if $PROGRAM_NAME == __FILE__
