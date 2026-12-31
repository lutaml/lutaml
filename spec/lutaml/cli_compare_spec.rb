# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "securerandom"
require "stringio"
require "tmpdir"
require "lutaml/cli"
require "lutaml/model/cli"

# lutaml/lutaml#2081: the unified `lutaml compare` command must cover every
# compare flow of the deprecated `lutaml-model` entrypoint before any removal
# can be considered. The legacy executable is kept indefinitely as a
# compatibility shim, so both entrypoints must produce identical output.
RSpec.describe "unified lutaml compare CLI" do
  let(:model_class_name) { "CliCompareModel#{SecureRandom.hex(4)}" }
  let(:temp_dir) { Dir.mktmpdir }

  let(:model_file) do
    write_file("model.rb", <<~RUBY)
      require "lutaml/model"

      class #{model_class_name} < Lutaml::Model::Serializable
        attribute :name, :string
        attribute :count, :integer

        xml do
          element "item"
          map_element "name", to: :name
          map_element "count", to: :count
        end

        json do
          map "name", to: :name
          map "count", to: :count
        end

        yaml do
          map "name", to: :name
          map "count", to: :count
        end

        toml do
          map "name", to: :name
          map "count", to: :count
        end
      end
    RUBY
  end

  let(:xml_first) do
    write_file("first.xml", "<item><name>A</name><count>1</count></item>")
  end
  let(:xml_second) do
    write_file("second.xml", "<item><name>B</name><count>2</count></item>")
  end
  let(:json_first) { write_file("first.json", '{"name":"A","count":1}') }
  let(:yaml_first) { write_file("first.yaml", "name: A\ncount: 1\n") }
  let(:yml_first) { write_file("first.yml", "name: A\ncount: 1\n") }
  let(:toml_first) { write_file("first.toml", "name = \"A\"\ncount = 1\n") }
  let(:malformed_xml) { write_file("malformed.xml", "<item><name>A</name>") }
  let(:malformed_yaml) do
    write_file("malformed.yml", "invalid: yaml: content: [unclosed")
  end

  after { FileUtils.rm_rf(temp_dir) }

  def write_file(name, content)
    path = File.join(temp_dir, name)
    File.write(path, content)
    path
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  def run_unified(*argv)
    capture_stdout { Lutaml::CLI.start(["compare", *argv]) }
  end

  def run_legacy(*argv)
    capture_stdout { Lutaml::Model::Cli.start(["compare", *argv]) }
  end

  def compare_argv(first, second)
    [first, second, "-m", model_file, "-r", model_class_name]
  end

  describe "compare flows" do
    it "compares XML with XML" do
      output = run_unified(*compare_argv(xml_first, xml_second))

      expect(output).to include("Differences between #{xml_first} and #{xml_second}:")
      expect(output).to include(model_class_name)
      expect(output).to include("Similarity score: 50.0%")
    end

    it "compares JSON with XML" do
      output = run_unified(*compare_argv(json_first, xml_second))

      expect(output).to include("Differences between #{json_first} and #{xml_second}:")
      expect(output).to include("Similarity score: 50.0%")
    end

    it "compares YAML with .yaml extension against XML" do
      output = run_unified(*compare_argv(yaml_first, xml_second))

      expect(output).to include("Similarity score: 50.0%")
    end

    it "compares YAML with .yml extension against XML" do
      output = run_unified(*compare_argv(yml_first, xml_second))

      expect(output).to include("Similarity score: 50.0%")
    end

    it "compares TOML with YAML" do
      output = run_unified(*compare_argv(toml_first, yaml_first))

      expect(output).to include("Similarity score: 100%")
    end

    it "compares XML with JSON" do
      output = run_unified(*compare_argv(xml_first, json_first))

      expect(output).to include("Similarity score: 100%")
    end

    it "compares XML with TOML" do
      output = run_unified(*compare_argv(xml_first, toml_first))

      expect(output).to include("Similarity score: 100%")
    end

    it "compares JSON, YAML, and TOML with themselves" do
      pairs = [
        [json_first, json_first],
        [yaml_first, yaml_first],
        [toml_first, toml_first],
      ]

      pairs.each do |first, second|
        output = run_unified(*compare_argv(first, second))

        expect(output).to include("Similarity score: 100%")
      end
    end

    it "reports 100% similarity for identical files" do
      output = run_unified(*compare_argv(xml_first, xml_first))

      expect(output).to include("Similarity score: 100%")
    end

    it "accepts long options in equals form before the paths" do
      output = run_unified(
        "--model-file=#{model_file}", "--root-class=#{model_class_name}",
        xml_first, xml_second
      )

      expect(output).to include("Similarity score: 50.0%")
    end

    it "rejects a missing compare file" do
      missing = File.join(temp_dir, "missing.xml")

      expect { run_unified(*compare_argv(missing, xml_second)) }
        .to raise_error(ArgumentError, "File not found: #{missing}")
    end

    it "rejects a missing model-file option" do
      expect do
        run_unified(xml_first, xml_second, "-r", model_class_name)
      end.to raise_error(ArgumentError, "model_file argument is required")
    end

    it "rejects a missing root-class option" do
      expect do
        run_unified(xml_first, xml_second, "-m", model_file)
      end.to raise_error(ArgumentError, "root_class argument is required")
    end

    it "rejects a model file that does not exist" do
      missing_model = File.join(temp_dir, "missing.rb")

      expect do
        run_unified(xml_first, xml_second, "-m", missing_model,
                    "-r", model_class_name)
      end.to raise_error(ArgumentError, "Model file not found: #{missing_model}")
    end

    it "rejects a root class that is not defined in the model file" do
      expect do
        run_unified(xml_first, xml_second, "-m", model_file,
                    "-r", "MissingRootClass")
      end.to raise_error(NameError, "MissingRootClass not defined in model-file")
    end

    it "reports malformed XML instead of comparing a recovered tree" do
      expect { run_unified(*compare_argv(malformed_xml, xml_second)) }
        .to raise_error(StandardError, /Error parsing file .*malformed\.xml/)
    end

    it "reports malformed YAML" do
      expect { run_unified(*compare_argv(malformed_yaml, xml_second)) }
        .to raise_error(StandardError, /Error parsing file .*malformed\.yml/)
    end

    it "describes compare in the unified command help" do
      output = capture_stdout { Lutaml::CLI.start(["help", "compare"]) }

      expect(output).to include("compare PATH_1 PATH_2")
      expect(output).to include("-m, [--model-file=MODEL_FILE]")
      expect(output).to include("-r, [--root-class=ROOT_CLASS]")
    end
  end

  describe "parity with the legacy lutaml-model entrypoint" do
    let(:flows) do
      {
        "XML vs XML" => [xml_first, xml_second],
        "JSON vs XML" => [json_first, xml_second],
        "YAML (.yaml) vs XML" => [yaml_first, xml_second],
        "YAML (.yml) vs XML" => [yml_first, xml_second],
        "TOML vs YAML" => [toml_first, yaml_first],
        "XML vs JSON" => [xml_first, json_first],
        "XML vs TOML" => [xml_first, toml_first],
        "JSON vs JSON" => [json_first, json_first],
        "YAML vs YAML" => [yaml_first, yaml_first],
        "TOML vs TOML" => [toml_first, toml_first],
        "identical XML files" => [xml_first, xml_first],
      }
    end

    it "produces identical output for every flow" do
      flows.each do |label, (first, second)|
        argv = compare_argv(first, second)

        expect(run_unified(*argv)).to eq(run_legacy(*argv)),
                                      "flow diverged: #{label}"
      end
    end
  end
end
