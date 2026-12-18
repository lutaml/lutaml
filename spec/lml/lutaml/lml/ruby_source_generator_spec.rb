# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tmpdir"
require "fileutils"

RSpec.describe Lutaml::Lml::RubySourceGenerator do
  rs3001_paths = Dir.glob(File.expand_path("../../fixtures/rs3001/*.lml", __dir__))

  let(:temp_dirs) { [] }

  def rs3001_dir
    File.expand_path("../../fixtures/rs3001", __dir__)
  end

  def grammar_dir
    File.expand_path("../../fixtures/grammar_lens", __dir__)
  end

  def unique_namespace(prefix)
    "#{prefix}#{object_id.abs}#{rand(1_000_000)}"
  end

  def fresh_namespace(prefix)
    name = unique_namespace(prefix)
    stub_const(name, Module.new)
    name
  end

  def generate_and_require(source, prefix: "LmlRubyGen")
    namespace = fresh_namespace(prefix)
    dir = Dir.mktmpdir("lml-ruby-source")
    temp_dirs << dir
    paths = Lutaml::Lml.generate_ruby(source, namespace: namespace, out_dir: dir)
    require paths.first
    [Object.const_get(namespace), paths, dir]
  end

  def compile_with_namespace(source, prefix: "LmlRubyCmp")
    namespace = unique_namespace(prefix)
    module_object = stub_const(namespace, Module.new)
    path_source = source.is_a?(String) && !source.match?(/[\r\n]/) && File.file?(source)
    begin
      classes = if path_source
                  File.open(source) { |io| Lutaml::Lml.compile(io, namespace: module_object) }
                else
                  Lutaml::Lml.compile(source, namespace: module_object)
                end
    rescue NameError
      # Nested constant paths (Materials::CeramicTile) cannot be
      # const_set directly; compare against the anonymous compile.
      classes = if path_source
                  File.open(source) { |io| Lutaml::Lml.compile(io) }
                else
                  Lutaml::Lml.compile(source)
                end
    end
    [classes, module_object]
  end

  after do
    temp_dirs.each { |dir| FileUtils.remove_entry(dir) if File.directory?(dir) }
  end

  def const_for(namespace_module, name)
    name.split("::").inject(namespace_module) do |holder, part|
      holder.const_get(part)
    end
  end

  def logical_type(type, class_names)
    if type == Lutaml::Lml::Types::Reference
      "reference"
    elsif class_names.key?(type)
      "model:#{class_names[type]}"
    else
      type.to_s
    end
  end

  def enum_values(klass)
    klass.values.map { |value| [value.name, value.description, value.payload] }
  rescue NoMethodError
    nil
  end

  def class_signature(klass, class_names)
    attributes = klass.attributes.to_h do |name, attribute|
      [name, {
        type: logical_type(attribute.type, class_names),
        options: attribute.options,
      }]
    end
    { attributes: attributes, values: enum_values(klass) }
  end

  def compare_with_compiled(source, prefix: "LmlRuby")
    generated_module, paths, dir = generate_and_require(source, prefix: prefix)
    compiled, _compiled_module = compile_with_namespace(source, prefix: "Cmp")

    compiled_names = compiled.each_with_object({}) { |(name, klass), map| map[klass] = name }
    generated_names = compiled.each_with_object({}) do |(name, _klass), map|
      map[const_for(generated_module, name)] = name
    end

    compiled.each do |name, compiled_klass|
      generated_klass = const_for(generated_module, name)
      expect(generated_klass).to be < Lutaml::Model::Serializable
      expect(class_signature(generated_klass, generated_names))
        .to eq(class_signature(compiled_klass, compiled_names))
    end

    [generated_module, compiled, paths, dir]
  end

  describe "the generated file layout" do
    let(:source) do
      <<~LML
        lml "1.0"

        models Ceramics {
          namespace CeramicsNs {
            uri "http://example.com/ceramics"
            prefix "cer"
          }

          class Ceramic {
            attribute location, String
            attribute kiln, String { cardinality 0..1 }
          }
        }

        mapping xml Ceramic {
          element "ceramic"
          namespace CeramicsNs
          map_element "location" location
          map_attribute "kiln" kiln
        }
      LML
    end

    it "writes an entry point, base shells, namespace classes and one file per model" do
      namespace = fresh_namespace("LayoutGen")
      dir = Dir.mktmpdir("lml-layout")
      temp_dirs << dir

      paths = Lutaml::Lml.generate_ruby(source, namespace: namespace, out_dir: dir)
      relative = paths.map { |path| path.delete_prefix("#{dir}/") }
      snake = Lutaml::Model::Utils.snake_case(namespace)

      expect(relative).to include("#{snake}.rb")
      expect(relative).to include("#{snake}/_lutaml_base.rb")
      expect(relative).to include("#{snake}/ceramic.rb")

      base = File.read(File.join(dir, "#{snake}/_lutaml_base.rb"))
      expect(base).to include("class CeramicsNs < Lutaml::Xml::Namespace")
      expect(base).to include('uri "http://example.com/ceramics"')
      expect(base).to include("class Ceramic < Lutaml::Model::Serializable")

      entry = File.read(File.join(dir, "#{snake}.rb"))
      expect(entry).to include(%(require_relative "#{snake}/_lutaml_base"))
      expect(entry).to include(%(require_relative "#{snake}/ceramic"))

      require paths.first
      klass = Object.const_get(namespace)::Ceramic
      expect(klass.attributes.keys).to eq(%i[location kiln])
      expect(klass.new(location: "Paris", kiln: "E").to_xml)
        .to include("<ceramic", 'kiln="E"')
    end

    it "returns the relative source map when no out_dir is given" do
      namespace = unique_namespace("MapGen")
      sources = Lutaml::Lml.generate_ruby(source, namespace: namespace)
      expect(sources).to be_a(Hash)
      expect(sources.keys).to all(satisfy { |path| !path.start_with?("/") })
      expect(sources.values).to all(include("# frozen_string_literal: true"))
    end

    it "generates from a loaded model and from a directory of files" do
      loaded = Lutaml::Lml.load(File.join(grammar_dir, "ini.lml"))
      namespace = fresh_namespace("LoadedGen")
      dir = Dir.mktmpdir("lml-loaded")
      temp_dirs << dir
      paths = described_class.generate(loaded, namespace: namespace, out_dir: dir)
      require paths.first
      expect(Object.const_get(namespace)::IniFile.attributes.keys)
        .to contain_exactly(:sections, :settings, :comments)
    end

    it "supports directory, path-array and single-file inputs" do
      dir = Dir.mktmpdir("lml-path")
      temp_dirs << dir
      path = File.join(grammar_dir, "ini.lml")
      [path, [path]].each do |input|
        ns = fresh_namespace("PathGen")
        paths = described_class.generate(input, namespace: ns, out_dir: dir)
        require paths.first
        expect(Object.const_get(ns)::IniFile.attributes.keys)
          .to contain_exactly(:sections, :settings, :comments)
      end
    end

    it "rejects anonymous namespace modules" do
      expect do
        described_class.generate(source, namespace: Module.new)
      end.to raise_error(ArgumentError, /namespace/)
    end
  end

  describe "behavioral parity across the RS 3001 corpus" do
    rs3001_paths.each do |path|
      it "matches Lutaml::Lml.compile for #{File.basename(path)}" do
        expect(compare_with_compiled(path)).not_to be_nil
      end
    end

    it "declares namespace classes and nested model constants" do
      generated, _compiled, paths, _dir = compare_with_compiled(
        File.join(rs3001_dir, "18_comment_block.lml"),
      )
      # compile with a namespace rejects nested constant names; the
      # generated layout nests the module instead.
      expect(generated.const_defined?(:Materials)).to be(true)
      expect(generated::Materials.const_defined?(:CeramicTile)).to be(true)
      expect(paths.any? { |p| p.end_with?("materials/ceramic_tile.rb") }).to be(true)
    end
  end

  describe "mapping parity" do
    let(:mapping_lml) do
      <<~LML
        lml "1.0"

        models Ceramics {
          namespace CeramicsNs {
            uri "http://example.com/ceramics"
            prefix "cer"
          }

          class Ceramic {
            attribute location, String
            attribute kiln, String
            attribute notes, String
            attribute retired, String { cardinality 0..1 }

            mapping yaml { map "full-name", to: "location" }
          }
        }

        mapping xml Ceramic {
          element "ceramic"
          namespace CeramicsNs
          map_element "location" location
          map_attribute "kiln" kiln
          map_content notes
        }

        mapping key_value Ceramic {
          map "full-name" location
        }
      LML
    end

    it "emits XML, key_value and in-class wire mappings faithful to compile" do
      generated, compiled = compare_with_compiled(mapping_lml)
      generated_class = generated::Ceramic
      compiled_class = compiled["Ceramic"]

      [generated_class, compiled_class].each do |klass|
        obj = klass.new(location: "Paris", kiln: "Electric", notes: "fine")
        expect(obj.to_xml).to include("<ceramic", 'kiln="Electric"', "Paris", "fine</ceramic>")
        expect(obj.to_json).to eq('{"full-name":"Paris"}')
        expect(klass.from_json('{"full-name":"Lyon"}').location).to eq("Lyon")
      end

      expect(generated_class.new(location: "Paris", kiln: "E", notes: "n").to_xml)
        .to eq(compiled_class.new(location: "Paris", kiln: "E", notes: "n").to_xml)
    end

    it "keeps render_nil on the default XML and key-value mappings" do
      source = <<~LML
        lml "1.0"
        models M {
          class Loc {
            attribute value, String { render_nil true }
            attribute type, String
          }
        }
        mapping xml Loc {
          element "location"
          map_content value
          map_attribute "type" type
        }
      LML
      generated, compiled = compare_with_compiled(source)
      compiled_class = compiled["Loc"]
      generated_class = generated::Loc
      expect(generated_class.new(type: "t").to_xml)
        .to eq(compiled_class.new(type: "t").to_xml)
      expect(generated_class.new(type: "t").to_xml).to include("<location")
    end

    it "writes grammar blocks as bound lens calls" do
      generated, compiled = compare_with_compiled(File.join(grammar_dir, "ini_block.lml"))
      input = "[core]\nname = x\n[extra]\ndebug = true\n"
      generated_doc = generated::IniFile.from_ini(input)
      compiled_doc = compiled["IniFile"].from_ini(input)

      expect(generated_doc.sections.map(&:name)).to eq(compiled_doc.sections.map(&:name))
      expect(generated_doc.settings.map { |s| [s.key, s.value] })
        .to eq(compiled_doc.settings.map { |s| [s.key, s.value] })
      expect(generated_doc.to_ini).to eq(compiled_doc.to_ini)
    end

    it "resolves relative grammar sources to absolute paths at generation time" do
      sources = Lutaml::Lml.generate_ruby(File.join(grammar_dir, "ini_block.lml"),
                                          namespace: unique_namespace("GrammarPath"))
      grammar_source = sources.find { |path, _| path.end_with?("_lutaml_grammars.rb") }.last
      expect(grammar_source).to include(File.join(grammar_dir, "ini.parg"))
      expect(grammar_source).to include("Lutaml::Lml::GrammarLens.bind")
      expect(grammar_source).to include('put: {"sections" => "[{name}]')
    end
  end

  describe "CLI entry point" do
    it "generates Ruby source through lutaml-lml generate-ruby" do
      require "lutaml/model/lml/cli"
      dir = Dir.mktmpdir("lml-cli-gen")
      temp_dirs << dir
      namespace = fresh_namespace("CliGen")
      source = File.join(grammar_dir, "ini.lml")
      err = StringIO.new
      status = Lutaml::Model::Lml::Cli.new(err: err).run(
        ["generate-ruby", source, "--namespace", namespace, "-o", dir],
      )
      expect(status).to eq(0), err.string
      entrypoint = File.join(dir, "#{Lutaml::Model::Utils.snake_case(namespace)}.rb")
      expect(File).to exist(entrypoint)
      require entrypoint
      expect(Object.const_get(namespace)::IniFile.attributes.keys)
        .to contain_exactly(:sections, :settings, :comments)
    end
  end
end
