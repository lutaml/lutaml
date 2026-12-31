# frozen_string_literal: true

require "spec_helper"
require "json_schemer"
require "tmpdir"
require "fileutils"
require "lutaml/model"
require "lutaml/model/lml"
require "lutaml/model/lml/plan_ir"
require_relative "../../scripts/release/compatibility_manifest"

RSpec.describe Release::CompatibilityManifest do
  let(:manifest_path) { described_class::DEFAULT_MANIFEST }
  let(:manifest) { described_class.read_json(manifest_path) }
  let(:corpus_index) { described_class.read_json(described_class::DEFAULT_CORPUS_INDEX) }

  def validate(manifest: manifest_path, docs: true)
    described_class.validate(
      manifest_path: manifest,
      schema_path: described_class::DEFAULT_SCHEMA,
      corpus_index: described_class::DEFAULT_CORPUS_INDEX,
      docs: docs,
    )
  end

  it "validates the committed manifest against the schema, tree and documentation" do
    expect(validate).to eq([])
  end

  it "pins the release version to the tree and keeps badge/report metadata complete" do
    expect(manifest.dig("release", "version")).to eq(Lutaml::Model::VERSION)
    expect(manifest.dig("release", "tag")).to eq("v#{Lutaml::Model::VERSION}")
    version = manifest.dig("release", "version")
    expect(manifest.dig("release", "line")).to eq("#{version.split('.')[0, 2].join('.')}.x")
    runtimes = manifest.fetch("runtimes")
    expect(runtimes.map { |runtime| runtime["id"] }).to eq(%w[ruby rust python typescript wasm])
    expect(runtimes.map { |runtime| runtime["report_id"] }).to eq(manifest.dig("conformance", "required_reports"))
    expect(runtimes.find { |runtime| runtime["id"] == "ruby" }["version"]).to eq(Lutaml::Model::VERSION)
    runtimes.reject { |runtime| runtime["id"] == "ruby" }.each do |runtime|
      expect(runtime["gate_revision"]).to match(/\A[0-9a-f]{40}\z/)
    end
    expect(runtimes.map { |runtime| runtime["badges"]["version_url"] }).to all(start_with("https://"))
  end

  it "mirrors the pinned corpus profiles, cases and data profiles" do
    profiles = manifest.fetch("profiles").to_h { |profile| [profile["id"], profile] }
    corpus_index.fetch("profiles").each do |id, entry|
      expect(profiles.fetch(id)["required_case_ids"]).to match_array(entry["required_case_ids"])
    end
    expect(profiles.fetch("expanded-names-text-v1")["kind"]).to eq("tree")
    expect(manifest.dig("contract", "xml_canon_profile")).to eq(corpus_index["xml_canon_profile"])
    expect(manifest.dig("contract", "data_profiles")).to eq(corpus_index["cases"].map { |item| item["data_profile"] }.uniq)
    expect(manifest.dig("contract", "lml_document_versions")).to include(1, 2)
    expect(manifest.dig("contract", "plan_ir", "name")).to eq(Lutaml::Model::Lml::PlanIR::IR_ID)
    expect(manifest.dig("contract", "plan_ir", "versions")).to eq(Lutaml::Model::Lml::PlanIR::SUPPORTED_VERSIONS)
  end

  it "records the stack layers with engine packages in each runtime" do
    layers = manifest.fetch("stack").to_h { |layer| [layer["id"], layer] }
    expect(layers.keys).to eq(%w[leptris yeptris teptris moxml canon metaschema])
    %w[leptris yeptris teptris].each do |engine|
      expect(layers.fetch(engine).fetch("packages").map { |pkg| pkg["runtime"] })
        .to match_array(%w[ruby rust python typescript])
    end
    expect(layers.fetch("moxml")["layer"]).to eq("processing-model")
    expect(layers.fetch("canon")["layer"]).to eq("canonicalization")
    expect(layers.fetch("metaschema")["layer"]).to eq("schema-language")
  end

  it "rejects a manifest whose release version drifts from version.rb" do
    Dir.mktmpdir do |directory|
      changed = manifest.merge("release" => manifest["release"].merge("version" => "9.9.9"))
      path = File.join(directory, "manifest.json")
      File.write(path, JSON.generate(changed))
      errors = validate(manifest: path, docs: false)
      expect(errors.join("\n")).to include("does not match lib/lutaml/model/version.rb")
    end
  end

  it "rejects schema violations with a pointer" do
    Dir.mktmpdir do |directory|
      changed = manifest.merge("unexpected" => true)
      path = File.join(directory, "manifest.json")
      File.write(path, JSON.generate(changed))
      errors = validate(manifest: path, docs: false)
      expect(errors.join("\n")).to include("schema")
    end
  end

  it "prints the conformance pins used by the release-train workflow" do
    pins = described_class.pins(manifest_path: manifest_path)
    expect(pins["version"]).to eq(Lutaml::Model::VERSION)
    expect(pins["testsuite_revision"]).to eq(manifest.dig("conformance", "testsuite_revision"))
    expect(pins["lutaml_rs_revision"]).to match(/\A[0-9a-f]{40}\z/)
    expect(pins["lutaml_py_revision"]).to match(/\A[0-9a-f]{40}\z/)
    expect(pins["lutaml_ts_revision"]).to match(/\A[0-9a-f]{40}\z/)
  end

  it "updates the manifest and runtime matrix together on a release bump" do
    Dir.mktmpdir do |directory|
      target = File.join(directory, "manifest.json")
      matrix = File.join(directory, "runtime-matrix.adoc")
      FileUtils.cp(manifest_path, target)
      File.write(matrix, File.read(described_class::RUNTIME_MATRIX))
      described_class.update_release(
        manifest_path: target,
        version: "0.12.75",
        date: "2027-01-02",
        matrix_path: matrix,
        stack_path: File.join(directory, "stack.adoc"),
      )
      updated = described_class.read_json(target)
      expect(updated.dig("release", "version")).to eq("0.12.75")
      expect(updated.dig("release", "tag")).to eq("v0.12.75")
      expect(updated.dig("release", "tagged_on")).to eq("2027-01-02")
      expect(updated.fetch("runtimes").find { |runtime| runtime["id"] == "ruby" }["version"]).to eq("0.12.75")
      expect(File.read(matrix)).to include("0.12.x (current release 0.12.75)")
      expect(File.read(matrix)).not_to include("current release 0.12.74")
    end
  end

  it "rewrites the runtime matrix marker for each runtime update" do
    text = File.read(described_class::RUNTIME_MATRIX)
    expect(described_class.replace_runtime_marker(text, "python", "0.1.4", "0.1.5"))
      .to include("current release 0.1.5")
    expect(described_class.replace_runtime_marker(text, "rust", "0.1.9", "0.1.10"))
      .to include("0.1.10 (current release")
    expect(described_class.replace_runtime_marker(text, "wasm", "0.1.9", "0.1.10"))
      .to include("with lutaml-rs 0.1.10")
  end
end
