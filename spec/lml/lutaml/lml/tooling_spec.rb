# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "lutaml/model/lml/cli"
require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"

RSpec.describe "LML authoring tools" do
  let(:repo_root) { File.expand_path("../../../..", __dir__) }

  def run_cli(*args)
    out = StringIO.new
    err = StringIO.new
    code = Lutaml::Model::Lml::Cli.new(out: out, err: err).run(args)
    [code, out.string, err.string]
  end

  describe "canonical formatter" do
    it "renders the stable canonical style idempotently" do
      source = "class  B { }\nclass A { }\n"
      formatted = Lutaml::Lml.format(source)

      expect(formatted).to eq("class B {\n}\n\nclass A {\n}\n")
      expect(Lutaml::Lml.format(formatted)).to eq(formatted)
      expect(Lutaml::Lml.parse_document(formatted).to_hash)
        .to eq(Lutaml::Lml.parse_document(source).to_hash)
    end

    it "formats attributes, enums, namespaces, and mappings deterministically" do
      source = <<~LML
        namespace ns "urn:ns" prefix "n"

        mapping xml Ceramic {
          element "ceramic"
          namespace ns
          map_element "glaze" glaze
        }

        class Ceramic {
          attribute glaze, Glaze
        }

        enum Glaze {
          value "matte"
        }
      LML
      formatted = Lutaml::Lml.format(source)

      expect(Lutaml::Lml.format(formatted)).to eq(formatted)
      expect(formatted).to include("namespace ns {\n  uri \"urn:ns\"\n  prefix n\n}")
      expect(formatted).to include("mapping xml Ceramic {")
      expect(formatted).to include("class Ceramic {\n  attribute glaze, Glaze\n}")
    end

    it "preserves require and include directives instead of expanding them" do
      Dir.mktmpdir do |dir|
        shared = File.join(dir, "shared.lml")
        main = File.join(dir, "main.lml")
        File.write(shared, "class Shared { }\n")
        File.write(main, <<~LML)
          lml "1.0"
          require "ceramics ~> 1.0"
          include shared.lml
          class Mine { }
        LML

        formatted = File.open(main) { |file| Lutaml::Lml.format(file) }

        expect(formatted).to include('require "ceramics ~> 1.0"')
        expect(formatted).to include("include shared.lml")
        expect(formatted).not_to include("class Shared")
        expect(Lutaml::Lml.format(formatted)).to eq(formatted)
      end
    end

    it "raises a structured diagnostic for unparseable input" do
      expect { Lutaml::Lml.format("class Broken {\n") }
        .to raise_error(Lutaml::Lml::Error) { |error|
          expect(error.diagnostic.code).to eq("parse/LML-001")
          expect(error.diagnostic.line).not_to be_nil
        }
    end

    it "formats and lints every RS 3001 conformance fixture" do
      corpus = Dir[fixtures_path("rs3001/*.lml")]
      expect(corpus).not_to be_empty

      corpus.each do |path|
        formatted = Lutaml::Lml.format(File.read(path))

        expect(Lutaml::Lml.format(formatted)).to eq(formatted), path
        codes = Lutaml::Lml.lint(formatted, path: path).map(&:code)
        expect(codes.grep(/\Aparse\//)).to be_empty, path
        expect(codes).not_to include("format/LML-F01"), path
      end
    end
  end

  describe "linter" do
    it "returns no diagnostics for a canonical valid document" do
      source = Lutaml::Lml.format("class Ok { }\n")

      expect(Lutaml::Lml.lint(source)).to eq([])
    end

    it "reports validation diagnostics with path, position, and remedy" do
      diagnostics = Lutaml::Lml.lint(
        "class Tile { }\nclass Tile { }\n",
        path: "tiles.lml", check_format: false,
      )

      expect(diagnostics.map(&:code)).to eq(["validation/LML-V01"])
      expect(diagnostics.first.file).to eq("tiles.lml")
      expect(diagnostics.first.to_s).to include("tiles.lml:1:7: [validation/LML-V01]")
      expect(diagnostics.first.to_s).to include("remedy:")
    end

    it "reports canonical formatting drift" do
      diagnostics = Lutaml::Lml.lint("class Ok { }\n", path: "ok.lml")

      expect(diagnostics.map(&:code)).to eq(["format/LML-F01"])
      expect(diagnostics.first.to_s).to include("ok.lml:1:1: [format/LML-F01]")
      expect(diagnostics.first.to_s).to include("lutaml lml fmt")
    end

    it "returns a parse diagnostic instead of raising" do
      diagnostics = Lutaml::Lml.lint("class Broken {\n", path: "broken.lml")

      expect(diagnostics.map(&:code)).to eq(["parse/LML-001"])
      expect(diagnostics.first.file).to eq("broken.lml")
    end

    it "reports a missing include as parse/LML-003" do
      Dir.mktmpdir do |dir|
        main = File.join(dir, "main.lml")
        File.write(main, "include missing.lml\nclass A { }\n")

        diagnostics = Lutaml::Lml.lint(File.read(main), path: main)

        expect(diagnostics.map(&:code)).to include("parse/LML-003")
      end
    end

    it "validates the spliced document from include directives" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "shared.lml"), "class Shared { }\nclass Shared { }\n")
        main = File.join(dir, "main.lml")
        File.write(main, "include shared.lml\nclass Mine { }\n")

        diagnostics = Lutaml::Lml.lint(File.read(main), path: main, check_format: false)

        expect(diagnostics.map(&:code)).to include("validation/LML-V01")
      end
    end

    it "reports a future language version as a warning" do
      source = Lutaml::Lml.format("lml \"99.0\"\nclass A { }\n")
      diagnostics = Lutaml::Lml.lint(source)

      expect(diagnostics.map(&:code)).to eq(["contract/LML-C06"])
      expect(diagnostics.first.severity).to eq("warning")
    end
  end

  describe "CLI fmt and lint" do
    it "rewrites a stale file and then passes --check" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "model.lml")
        File.write(path, "class B { }\nclass A { }\n")

        code, out, err = run_cli("fmt", path)
        expect(code).to eq(0)
        expect(out).to eq("")
        expect(err).to eq("")
        expect(File.read(path)).to eq("class B {\n}\n\nclass A {\n}\n")

        code, out, err = run_cli("fmt", "--check", path)
        expect(code).to eq(0)
        expect(out).to eq("")
        expect(err).to eq("")
      end
    end

    it "fails --check with an actionable diagnostic without writing" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "model.lml")
        original = "class B { }\nclass A { }\n"
        File.write(path, original)

        code, out, err = run_cli("fmt", "--check", path)

        expect(code).to eq(1)
        expect(out).to eq("")
        expect(err).to include(path)
        expect(err).to include("format/LML-F01")
        expect(err).to include("remedy:")
        expect(File.read(path)).to eq(original)
      end
    end

    it "fails fmt on a syntax error and leaves the file untouched" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "broken.lml")
        File.write(path, "class Broken {\n")

        code, out, err = run_cli("fmt", path)

        expect(code).to eq(1)
        expect(out).to eq("")
        expect(err).to include("parse/LML-001")
        expect(File.read(path)).to eq("class Broken {\n")
      end
    end

    it "lints a clean canonical file with exit status zero" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "clean.lml")
        File.write(path, Lutaml::Lml.format("class Ok { attribute name, String }\n"))

        code, out, err = run_cli("lint", path)

        expect(code).to eq(0)
        expect(out).to eq("")
        expect(err).to eq("")
      end
    end

    it "fails lint on validation and formatting errors" do
      Dir.mktmpdir do |dir|
        duplicate = File.join(dir, "duplicate.lml")
        stale = File.join(dir, "stale.lml")
        File.write(duplicate, Lutaml::Lml.format("class Tile { }\nclass Tile { }\n"))
        File.write(stale, "class Ok { }\n")

        code, _out, err = run_cli("lint", duplicate)
        expect(code).to eq(1)
        expect(err).to include("validation/LML-V01")
        expect(err).not_to include("format/LML-F01")

        code, _out, err = run_cli("lint", stale)
        expect(code).to eq(1)
        expect(err).to include("format/LML-F01")
      end
    end

    it "walks directories recursively for .lml and .lutaml files" do
      Dir.mktmpdir do |dir|
        nested = File.join(dir, "models")
        FileUtils.mkdir_p(nested)
        File.write(File.join(nested, "ok.lml"), Lutaml::Lml.format("class Ok { }\n"))
        File.write(File.join(nested, "better.lutaml"), "class Better { }\n")

        code, _out, err = run_cli("fmt", "--check", dir)

        expect(code).to eq(1)
        expect(err).to include("better.lutaml")
        expect(err).not_to include("ok.lml")
      end
    end

    it "rejects a missing path and an empty directory" do
      Dir.mktmpdir do |dir|
        code, _out, err = run_cli("lint", File.join(dir, "missing.lml"))
        expect(code).to eq(1)
        expect(err).to include("no such file")

        code, _out, err = run_cli("lint", dir)
        expect(code).to eq(1)
        expect(err).to include("no .lml or .lutaml files found")
      end
    end

    it "exposes the new commands in usage" do
      code, out, _err = run_cli("--help")

      expect(code).to eq(0)
      expect(out).to include("fmt [--check] PATH...")
      expect(out).to include("lint PATH...")
      expect(out).to include("resolve FILE --registry DIR")
      expect(out).to include("package pack DIR")
    end

    it "runs through the lutaml lml command path" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "model.lml")
        File.write(path, "class B { }\nclass A { }\n")
        stub = File.join(dir, "stub")
        FileUtils.mkdir_p(File.join(stub, "lutaml", "uml"))
        File.write(File.join(stub, "lutaml", "uml", "cli.rb"), <<~RUBY)
          require "thor"
          module Lutaml
            module Uml
              class Cli < Thor
              end
            end
          end
        RUBY

        _stdout, stderr, status = Open3.capture3(
          RbConfig.ruby,
          "-I", stub,
          "-I", File.join(repo_root, "lib"),
          File.join(repo_root, "exe", "lutaml"), "lml", "fmt", "--check", path,
          chdir: dir,
        )

        expect(status.exitstatus).to eq(1)
        expect(stderr).to include("format/LML-F01")
      end
    end
  end
end
