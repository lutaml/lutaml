# frozen_string_literal: true

require "spec_helper"
require "lutaml/model/lml/cli"
require "json"
require "yaml"
require "tmpdir"
require "stringio"

RSpec.describe "Lutaml::Model::Lml::Cli interop bridge commands" do
  let(:fixtures) { File.expand_path("../../../fixtures/interop", __dir__) }
  let(:directory) { Dir.mktmpdir("lutaml-interop-cli") }

  after { FileUtils.remove_entry(directory) }

  def run_cli(*args)
    out = StringIO.new
    err = StringIO.new
    status = Lutaml::Model::Lml::Cli.new(out: out, err: err).run(args)
    [out.string, err.string, status]
  end

  it "imports a LinkML schema and writes the LML model and fidelity report" do
    output = File.join(directory, "person.lml")
    report = File.join(directory, "report.json")
    _out, err, status = run_cli(
      "import-linkml", File.join(fixtures, "linkml/person_schema.yaml"),
      "-o", output, "--report", report
    )

    expect(status).to eq(0), err
    expect(err).to eq("")
    lml = File.read(output)
    expect(lml).to include("class Person < Entity")
    data = JSON.parse(File.read(report))
    expect(data["direction"]).to eq("import")
    expect(data["findings"].map { |finding| finding["disposition"] }).to eq(["ignored"])
  end

  it "exports LML back to LinkML YAML" do
    lml_path = File.join(directory, "person.lml")
    yaml_path = File.join(directory, "person.yaml")
    run_cli("import-linkml", File.join(fixtures, "linkml/person_schema.yaml"),
            "-o", lml_path)
    _out, err, status = run_cli("export-linkml", lml_path, "-o", yaml_path,
                                "--name", "person")

    expect(status).to eq(0), err
    schema = YAML.safe_load_file(yaml_path)
    expect(schema["name"]).to eq("person")
    expect(schema["classes"]["Person"]["is_a"]).to eq("Entity")
    expect(schema["enums"]["Status"]["permissible_values"]).to include("in-progress")
  end

  it "imports Pydantic Python source and JSON Schema" do
    from_python = File.join(directory, "from_python.lml")
    from_schema = File.join(directory, "from_schema.lml")
    _out, err, status = run_cli(
      "import-pydantic", File.join(fixtures, "pydantic/models.py"),
      "-o", from_python, "--model-name", "PydanticModels"
    )
    expect(status).to eq(0), err
    expect(File.read(from_python)).to include('map "full_name" name')

    _out, err, status = run_cli(
      "import-pydantic", File.join(fixtures, "pydantic/person_schema.json"),
      "-o", from_schema
    )
    expect(status).to eq(0), err
    expect(File.read(from_schema)).to include("class Person")
  end

  it "exports LML as Pydantic Python and Pydantic JSON Schema" do
    lml_path = File.join(directory, "person.lml")
    python_path = File.join(directory, "person.py")
    schema_path = File.join(directory, "person.schema.json")
    run_cli("import-linkml", File.join(fixtures, "linkml/person_schema.yaml"),
            "-o", lml_path)

    _out, err, status = run_cli("export-pydantic", lml_path, "-o", python_path)
    expect(status).to eq(0), err
    expect(File.read(python_path)).to include("class Entity(BaseModel):")
    expect(File.read(python_path)).to include("class Person(Entity):")

    _out, err, status = run_cli(
      "export-pydantic", lml_path, "-o", schema_path,
      "--format", "json-schema", "--root", "Person"
    )
    expect(status).to eq(0), err
    schema = JSON.parse(File.read(schema_path))
    expect(schema["title"]).to eq("Person")
    expect(schema["$defs"]["Status"]["enum"]).to contain_exactly(
      "active", "in-progress", "retired"
    )
  end

  it "refuses unsupported constructs in strict mode with a single-line error" do
    output = File.join(directory, "unsupported.lml")
    _out, err, status = run_cli(
      "import-linkml", File.join(fixtures, "linkml/unsupported.yaml"),
      "-o", output, "--strict"
    )

    expect(status).to eq(1)
    expect(err.lines.length).to eq(1)
    expect(err).to include("classes.Record.tree_root")
    expect(File.exist?(output)).to be(false)
  end

  it "reports invalid arguments and missing files without a backtrace" do
    _out, err, status = run_cli("import-linkml",
                                File.join(fixtures, "linkml/person_schema.yaml"))
    expect(status).to eq(1)
    expect(err).to include("argument")

    _out, err, status = run_cli(
      "export-pydantic", File.join(directory, "missing.lml"), "-o",
      File.join(directory, "x.py")
    )
    expect(status).to eq(1)
    expect(err).to include("No such file")

    _out, err, status = run_cli(
      "export-pydantic", File.join(fixtures, "linkml/person_schema.yaml"),
      "-o", File.join(directory, "x.py"), "--format", "bogus"
    )
    expect(status).to eq(1)
    expect(err).to include("--format python or json-schema")
  end

  it "prints the interop commands in usage" do
    out, _err, status = run_cli("--help")
    expect(status).to eq(0)
    expect(out).to include(
      "import-linkml", "export-linkml", "import-pydantic", "export-pydantic"
    )
  end
end
