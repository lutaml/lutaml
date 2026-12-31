# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "tmpdir"

# lutaml/lutaml#1573: the lutaml command-line root comes home to the gem.
# The root owns help/version and the in-gem LML bundle commands; family
# subcommands register through the seam and degrade to an install hint
# when their gem is absent.
RSpec.describe "the lutaml CLI root" do
  def run_cli(*args)
    Open3.capture3(RbConfig.ruby, "-I", "lib", "exe/lutaml", *args)
  end

  it "answers --help with the command list" do
    stdout, _stderr, status = run_cli("--help")

    expect(status).to be_success
    expect(stdout).to include("lutaml lml COMMAND")
    expect(stdout).to include("lutaml version")
    expect(stdout).to include("lutaml export ROOT...")
    expect(stdout).to include("lutaml sign ARTIFACT")
    expect(stdout).to include("lutaml receipt ROOT...")
  end

  it "answers bare invocation with help" do
    stdout, _stderr, status = run_cli

    expect(status).to be_success
    expect(stdout).to include("Commands:")
  end

  it "prints the gem version" do
    stdout, _stderr, status = run_cli("version")

    expect(status).to be_success
    expect(stdout).to match(/\Alutaml \d+\.\d+\.\d+/)
  end

  it "passes LML bundle commands through to the in-gem CLI" do
    stdout, _stderr, status = run_cli("lml", "--help")

    expect(status).to be_success
    expect(stdout).to include("export <Const...>")
    expect(stdout).to include("verify <bundle.json>")
  end

  it "degrades a family command whose gem is not installed to a hint" do
    stdout, stderr, status = run_cli("uml", "--help")

    expect(status).not_to be_success
    expect(stdout).to be_empty
    expect(stderr).to include("lutaml-uml")
    expect(stderr).to include("not installed")
  end

  it "raises no LoadError for a family command (the #1573 acceptance)" do
    _stdout, stderr, _status = run_cli("xmi", "dump")

    expect(stderr).not_to include("LoadError")
    expect(stderr).to include("lutaml-uml")
  end

  it "runs compare through the unified lutaml entrypoint" do
    model = <<~RUBY
      require "lutaml/model"
      class UnifiedCliCompareModel < Lutaml::Model::Serializable
        attribute :name, :string
        json { map "name", to: :name }
      end
    RUBY
    Dir.mktmpdir do |dir|
      model_path = File.join(dir, "model.rb")
      first = File.join(dir, "first.json")
      second = File.join(dir, "second.json")
      File.write(model_path, model)
      File.write(first, '{"name":"A"}')
      File.write(second, '{"name":"B"}')

      stdout, stderr, status = run_cli(
        "compare", first, second,
        "-m", model_path, "-r", "UnifiedCliCompareModel"
      )

      expect(status).to be_success, stderr
      expect(stdout).to include("Similarity score:")
    end
  end

  it "registers a family subcommand contributed through the seam" do
    probe = <<~RUBY
      require "lutaml/cli"
      require "thor"

      class ProbeUmlCli < Thor
        desc "dump", "Dump"
        def dump
          puts "probe-dump-ok"
        end
      end

      Lutaml::CLI.register_subcommand(ProbeUmlCli, "uml", "probe uml")
      Lutaml::CLI.start(["uml", "dump"])
    RUBY
    stdout, _stderr, status = Open3.capture3(RbConfig.ruby, "-I", "lib",
                                             "-e", probe)

    expect(status).to be_success
    expect(stdout).to include("probe-dump-ok")
  end
end
