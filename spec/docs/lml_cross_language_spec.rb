# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "tmpdir"

# Executes every code block of the cross-language guide, in document order,
# in an empty directory, so the published examples cannot rot.
RSpec.describe "docs/_guides/lml-cross-language.adoc examples" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:guide) { File.read(File.join(repo_root, "docs/_guides/lml-cross-language.adoc")) }
  let(:blocks) do
    guide.scan(/^\[source,(\w+)\]\n----\n(.*?)^----$/m)
  end
  let(:directory) { Dir.mktmpdir("lml-guide") }
  let(:ruby) { blocks.filter_map { |lang, src| src if lang == "ruby" } }

  after { FileUtils.remove_entry(directory) }

  def run_ruby(source, name)
    path = File.join(directory, name)
    File.write(path, source)
    Open3.capture3(RbConfig.ruby, "-I#{File.join(repo_root, 'lib')}", path,
                   chdir: directory)
  end

  it "runs every Ruby example, with models.rb created by the guide" do
    expect(ruby.length).to be >= 5

    ruby.each_with_index do |source, index|
      name = source.start_with?("# models.rb") ? "models.rb" : "example_#{index}.rb"
      if name == "models.rb"
        File.write(File.join(directory, name), source)
        next
      end
      next if source.include?("PIN = ") # covered by the pin example below

      _out, err, status = run_ruby(source, name)
      expect(status.exitstatus).to eq(0), "block #{index} failed:\n#{source}\n#{err}"
    end
  end

  it "pins the artifact consumer to the digest the producer prints" do
    File.binwrite(File.join(directory, "models.rb"),
               ruby.find { |s| s.start_with?("# models.rb") })
    producer = ruby.find { |s| s.include?("manifest.json") && s.include?("puts ") }
    consumer = ruby.find { |s| s.include?("PIN = ") }
    out, err, status = run_ruby(producer, "producer.rb")
    expect(status.exitstatus).to eq(0), err

    expect(consumer).to include(%(PIN = "#{out.strip}"))

    _out, err, status = run_ruby(consumer, "consumer_ok.rb")
    expect(status.exitstatus).to eq(0), err

    File.binwrite(File.join(directory, "models.rb"), "# tampered\n")
    _out, err, status = run_ruby(consumer, "consumer.rb")
    expect(status.exitstatus).not_to eq(0)
    expect(err).to include("checksum_mismatch")
  end

  it "leaves no unrunnable Ruby example in the contract reference" do
    reference = File.read(File.join(repo_root, "docs/_references/lml-contract.adoc"))
    sources = reference.scan(/^\[source,ruby\]\n----\n(.*?)^----$/m).flatten

    sources.each do |source|
      expect(source).not_to match(/Example::\w+/)
    end
  end

  it "runs the lutaml-lml commands against the guide's models.rb" do
    File.binwrite(File.join(directory, "models.rb"),
               ruby.find { |s| s.start_with?("# models.rb") })
    shell = blocks.find { |lang, _| lang == "shell" }.last
    commands = shell.gsub("\\\n", " ").lines.map(&:strip).reject(&:empty?)
    expect(commands.length).to eq(3)

    commands.each do |command|
      words = command.split
      expect(words.shift).to eq("lutaml-lml")
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(repo_root, 'lib')}",
        File.join(repo_root, "exe/lutaml-lml"), *words, chdir: directory
      )
      expect(status.exitstatus).to eq(0), "#{command}\n#{err}"
      expect(out).to eq("")
    end
  end
end
