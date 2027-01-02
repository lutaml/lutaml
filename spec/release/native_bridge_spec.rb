# frozen_string_literal: true

require "spec_helper"
require "json_schemer"
require "tmpdir"
require "fileutils"
require_relative "../../scripts/release/native_bridge"

RSpec.describe Release::NativeBridge do
  let(:manifest_path) { described_class::DEFAULT_MANIFEST }
  let(:schema_path) { described_class::DEFAULT_SCHEMA }

  def with_native_tree
    Dir.mktmpdir("native-bridge") do |root|
      %w[
        ext/lutaml_rs_native/Cargo.toml
        ext/lutaml_rs_native/Cargo.lock
        lib/lutaml/native.rb
        docs/native-seam.adoc
      ].each do |relative|
        destination = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(destination))
        FileUtils.cp(File.join(described_class::ROOT, relative), destination)
      end
      yield root
    end
  end

  def validate(root: described_class::ROOT, docs: true)
    described_class.validate(
      manifest_path: manifest_path,
      schema_path: schema_path,
      docs: docs,
      root: root,
    )
  end

  it "validates the committed native bridge manifest and docs" do
    expect(validate).to eq([])
  end

  it "pins the extension, crate, magnus and rb-sys versions" do
    pins = described_class.pins(manifest_path: manifest_path)
    expect(pins["extension_package"]).to eq("lutaml-rs-native")
    expect(pins["extension_version"]).to eq("0.1.12")
    expect(pins["crate_version"]).to eq("0.1.12")
    expect(pins["magnus_version"]).to eq("0.9.5")
    expect(pins["rb_sys_version"]).to eq("0.9.130")
    expect(pins["minimum_extension_version"]).to eq("0.1.0")
  end

  it "rejects Cargo.toml extension version drift" do
    with_native_tree do |root|
      cargo = File.join(root, "ext/lutaml_rs_native/Cargo.toml")
      File.write(cargo, File.read(cargo).sub('version = "0.1.12"', 'version = "0.1.10"'))
      expect(validate(root: root, docs: false).join("\n"))
        .to include("Cargo.toml version 0.1.10 does not match 0.1.12")
    end
  end

  it "rejects lutaml-rs crate dependency drift" do
    with_native_tree do |root|
      cargo = File.join(root, "ext/lutaml_rs_native/Cargo.toml")
      File.write(cargo, File.read(cargo).sub('lutaml-rs = { version = "=0.1.12"',
                                             'lutaml-rs = { version = "=0.1.10"'))
      expect(validate(root: root, docs: false).join("\n"))
        .to include("Cargo.toml lutaml-rs dependency versions")
    end
  end

  it "rejects magnus version drift in an inline table" do
    with_native_tree do |root|
      cargo = File.join(root, "ext/lutaml_rs_native/Cargo.toml")
      File.write(cargo, File.read(cargo).sub('magnus = { version = "=0.9.5"',
                                             'magnus = { version = "=0.9.4"'))
      expect(validate(root: root, docs: false).join("\n"))
        .to include("Cargo.toml magnus version 0.9.4 does not match 0.9.5")
    end
  end

  it "rejects Cargo.lock drift against the manifest" do
    with_native_tree do |root|
      lock = File.join(root, "ext/lutaml_rs_native/Cargo.lock")
      text = File.read(lock).sub("name = \"lutaml-rs\"\nversion = \"0.1.12\"",
                                  "name = \"lutaml-rs\"\nversion = \"0.1.10\"")
      File.write(lock, text)
      expect(validate(root: root, docs: false).join("\n"))
        .to include("Cargo.lock lutaml-rs versions")
    end
  end

  it "rejects Cargo.toml default feature drift" do
    with_native_tree do |root|
      cargo = File.join(root, "ext/lutaml_rs_native/Cargo.toml")
      File.write(cargo, File.read(cargo).sub('default = ["canon"]',
                                             'default = ["grammar"]'))
      expect(validate(root: root, docs: false).join("\n"))
        .to include("Cargo.toml default features")
    end
  end

  it "rejects documentation that omits the pinned bridge markers" do
    with_native_tree do |root|
      docs = File.join(root, "docs/native-seam.adoc")
      File.write(docs, File.read(docs).sub("`magnus` 0.9.5", "magnus"))
      expect(validate(root: root).join("\n"))
        .to include("omits native-bridge marker")
    end
  end

  it "rejects a native seam minimum version mismatch" do
    with_native_tree do |root|
      seam = File.join(root, "lib/lutaml/native.rb")
      File.write(seam, File.read(seam).sub('MIN_NATIVE_VERSION = "0.1.0"',
                                           'MIN_NATIVE_VERSION = "0.0.9"'))
      expect(validate(root: root, docs: false).join("\n"))
        .to include("native seam MIN_NATIVE_VERSION 0.0.9")
    end
  end
end
