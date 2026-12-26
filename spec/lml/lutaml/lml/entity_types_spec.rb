# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"

def ractor_entity_types_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe Lutaml::Lml::EntityTypes do
  it "registers all four entity models" do
    expect(described_class.all).to eq(
      [
        Lutaml::Lml::UmlClass,
        Lutaml::Lml::Enum,
        Lutaml::Lml::DataType,
        Lutaml::Lml::PrimitiveType,
      ],
    )
  end

  it "indexes models by their declared entity_type symbol" do
    expect(described_class.by_symbol).to eq(
      classes: Lutaml::Lml::UmlClass,
      enums: Lutaml::Lml::Enum,
      data_types: Lutaml::Lml::DataType,
      primitives: Lutaml::Lml::PrimitiveType,
    )
  end

  it "excludes enums from classifiable types" do
    expect(described_class.classifiable).not_to include(Lutaml::Lml::Enum)
    expect(described_class.classifiable).to include(Lutaml::Lml::UmlClass)
  end

  it "keeps every entity_type symbol a Document collection reader" do
    doc = Lutaml::Lml::Document.new
    described_class.symbols.each do |symbol|
      expect { doc.public_send(symbol) }.not_to raise_error
    end
  end

  it "preserves imported primitives through view resolution" do
    dir = Dir.mktmpdir
    model = File.join(dir, "model.lutaml")
    File.write(model, <<~LML)
      class Foo { }
      primitive Bar
    LML
    view = File.join(dir, "view.lutaml")
    File.write(view, 'view V { import "model.lutaml" }')

    doc = Lutaml::Lml.parse(File.open(view))
    expect(doc.classes.map(&:name)).to eq(["Foo"])
    expect(doc.primitives.map(&:name)).to eq(["Bar"])
  ensure
    FileUtils.rm_rf(dir)
  end

  # Both tables are global read-only content: the main context publishes
  # them frozen and every Ractor reads the same table. The by_symbol memo
  # used to be an unfrozen Hash on the module, which a worker cannot read
  # (lutaml/lutaml#1910).
  describe "in a worker Ractor" do
    it "reads the tables the main context published, by identity" do
      skip_without_ractor_workers

      main_all = described_class.all
      main_by_symbol = described_class.by_symbol
      expect(Lutaml::Context.published?(main_all)).to be(true)
      expect(Lutaml::Context.published?(main_by_symbol)).to be(true)

      same_tables = ractor_entity_types_value(
        Ractor.new(described_class, main_all, main_by_symbol) do |types, expected_all, expected_by_symbol|
          [
            types.all.equal?(expected_all),
            types.by_symbol.equal?(expected_by_symbol),
          ]
        end,
      )

      expect(same_tables).to eq([true, true])
    end

    it "answers the derived readers in a worker" do
      skip_without_ractor_workers

      expected_symbols = described_class.symbols
      expected_classifiable = described_class.classifiable.map(&:entity_type)

      answers = ractor_entity_types_value(Ractor.new(described_class) do |types|
        [
          types.symbols,
          types.classifiable.map(&:entity_type),
          types.by_symbol.values,
        ]
      end)

      expect(answers[0]).to eq(expected_symbols)
      expect(answers[1]).to eq(expected_classifiable)
      expect(answers[2]).to all(be_a(Class))
    end

    it "builds its own table when it runs before the main context does" do
      skip_without_ractor_workers

      # A fresh process: nothing in main has touched the registry before
      # the worker, so the worker memoizes its own copy in its Context.
      probe = <<~'RUBY'
        require "lutaml/lml"
        # Ruby 3.3 refuses a require by autoload in a worker (#1866).
        Lutaml.warm_for_ractors!
        ractor = Ractor.new do
          table = Lutaml::Lml::EntityTypes.by_symbol
          "#{table.keys.join(',')}|#{table.equal?(Lutaml::Lml::EntityTypes.by_symbol)}"
        end
        puts "RESULT=#{ractor.respond_to?(:value) ? ractor.value : ractor.take}"
      RUBY
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", "lib", "-e", probe)

      expect(status).to be_success, stderr
      expect(stdout).to include("RESULT=classes,enums,data_types,primitives|true")
    end
  end
end
