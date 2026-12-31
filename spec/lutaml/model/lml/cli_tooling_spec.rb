# frozen_string_literal: true

require "spec_helper"
require "lutaml/model/lml/cli"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "tmpdir"

RSpec.describe "LML CLI authoring and package commands" do
  def run_cli(*args)
    out = StringIO.new
    err = StringIO.new
    code = Lutaml::Model::Lml::Cli.new(out: out, err: err).run(args)
    [code, out.string, err.string]
  end

  def pack(dir, name: "ceramics", version: "1.0.0", namespace: "ceramics")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{name}.lml"), <<~LML)
      class Ceramic {
        attribute glaze, Glaze
      }

      enum Glaze {
        value "matte"
      }
    LML
    code, _out, err = run_cli(
      "package", "pack", dir, "--name", name, "--version", version,
      "--namespace", namespace,
    )
    expect(code).to eq(0), err
    Lutaml::Lml::ModelPackage.load(dir)
  end

  def write_registry(root, packages)
    root = File.expand_path(root)
    entries = packages.map do |package|
      relative = Pathname.new(package.root).relative_path_from(Pathname.new(root)).to_s
      Lutaml::Lml::PackageRegistry::PackageEntry.new(
        name: package.name, version: package.version,
        path: relative, digest: package.digest,
      )
    end
    index = Lutaml::Lml::PackageRegistry::Index.new(
      lml_registry: 1, packages: entries,
    )
    File.write(File.join(root, "lml-registry.json"),
               "#{JSON.pretty_generate(index.to_hash)}\n")
  end

  it "packs, verifies, and lists a package and its registry" do
    Dir.mktmpdir do |root|
      package = pack(File.join(root, "ceramics-1.0.0"))
      write_registry(root, [package])

      expect(File.file?(File.join(root, "ceramics-1.0.0", "lml-package.json"))).to be(true)
      expect(run_cli("package", "verify", package.root)).to eq([0, "", ""])
      expect(run_cli("package", "verify", root)).to eq([0, "", ""])

      code, out, err = run_cli("package", "list", root)
      expect(code).to eq(0)
      expect(err).to eq("")
      expect(out.lines).to eq(["ceramics 1.0.0 #{package.digest} ceramics\n"])
    end
  end

  it "refuses to overwrite a manifest without --force" do
    Dir.mktmpdir do |dir|
      pack(dir)

      code, _out, err = run_cli(
        "package", "pack", dir, "--name", "ceramics", "--version", "1.0.0",
        "--namespace", "ceramics",
      )
      expect(code).to eq(1)
      expect(err).to include("already exists")

      code, _out, err = run_cli(
        "package", "pack", dir, "--name", "ceramics", "--version", "1.0.0",
        "--namespace", "ceramics", "--force",
      )
      expect(code).to eq(0), err
    end
  end

  it "reports a tampered package during verify" do
    Dir.mktmpdir do |dir|
      package = pack(dir)
      File.write(File.join(package.root, "ceramics.lml"), "class Tampered { }\n")

      code, out, err = run_cli("package", "verify", package.root)

      expect(code).to eq(1)
      expect(out).to eq("")
      expect(err).to include("mismatch")
      expect(err).to include("ceramics.lml")
    end
  end

  it "resolves a consumer document to canonical output or a file" do
    Dir.mktmpdir do |root|
      package = pack(File.join(root, "ceramics-1.0.0"))
      write_registry(root, [package])
      consumer = File.join(root, "consumer.lml")
      File.write(consumer, <<~LML)
        require "ceramics ~> 1.0"

        class Studio {
          attribute featured, Ceramic
        }
      LML

      code, out, err = run_cli("resolve", consumer, "--registry", root)
      expect(code).to eq(0), err
      expect(err).to eq("")
      expect(out).not_to include("require")
      expect(Lutaml::Lml.parse_document(out).classes.map(&:name))
        .to contain_exactly("Studio", "Ceramic")

      output = File.join(root, "resolved.lml")
      code, out, err = run_cli(
        "resolve", consumer, "--registry", root, "-o", output,
      )
      expect(code).to eq(0), err
      expect(out).to eq("")
      expect(File.read(output)).to include("class Studio")
    end
  end

  it "reports package resolution errors with exit status one" do
    Dir.mktmpdir do |root|
      package = pack(File.join(root, "ceramics-1.0.0"))
      write_registry(root, [package])
      consumer = File.join(root, "consumer.lml")
      File.write(consumer, 'require "ceramics >= 9.0.0"' "\nclass Studio { }\n")

      code, out, err = run_cli("resolve", consumer, "--registry", root)

      expect(code).to eq(1)
      expect(out).to eq("")
      expect(err).to include("no version of ceramics satisfies")
    end
  end

  it "rejects malformed package command invocations" do
    expect(run_cli("package", "unknown")[2]).to include("argument")
    expect(run_cli("package", "pack")[2]).to include("argument")
    expect(run_cli("package", "pack", ".")[2]).to include("--name")
    expect(run_cli("package", "verify")[2]).to include("argument")
    expect(run_cli("package", "list")[2]).to include("argument")
    expect(run_cli("resolve", "x.lml")[2]).to include("--registry")
  end
end
