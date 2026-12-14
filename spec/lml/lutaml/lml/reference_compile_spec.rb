# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tempfile"

# lutaml/lutaml#1629: a `type reference:(Class.attr)` attribute compiles
# with the introspectable reference type, and a reference literal
# (`ref:(path)`) hydrates to its path string — consumers read plain
# strings while the type stays recognizable as a reference.
RSpec.describe "compiled reference attributes" do
  def compile(source)
    file = Tempfile.new(%w[ref .lml])
    file.write(source)
    file.rewind
    Lutaml::Lml::ModelCompiler.new.load(file.path)
  ensure
    file&.close
  end

  let(:compiled) do
    compile(<<~LML)
      models M {
        class Catalog {
          attribute items, Item { cardinality 0..n }
        }
        class Item {
          attribute owner {
            type reference:(Catalog)
          }
          attribute name, String
        }
      }
      instances {
        Catalog "cat1" {
          items = ["it1"]
        }
        Item "it1" {
          name = "A"
          owner = ref:(cat1)
        }
      }
    LML
  end

  it "types the attribute as the LML reference type" do
    owner = compiled["Item"].attributes[:owner]

    expect(owner.type).to be(Lutaml::Lml::Types::Reference)
    expect(owner.type <= Lutaml::Model::Type::String).to be(true)
  end

  it "hydrates a reference literal to its path string" do
    source = <<~LML
      models M {
        class Item {
          attribute owner {
            type reference:(Catalog)
          }
          attribute name, String
        }
      }
      instance "it1" Item {
        name = "A"
        owner = ref:(cat1)
      }
    LML
    file = Tempfile.new(%w[ref .lml])
    file.write(source)
    file.close
    path = file.path
    compiler = Lutaml::Lml::ModelCompiler.new
    compiler.load(path)
    hydrated = compiler.hydrate(File.read(path))
    item = hydrated.is_a?(Hash) ? hydrated[:instance] : hydrated

    expect(item.owner).to eq("cat1")
    expect(item.name).to eq("A")
  ensure
    file.unlink
  end

  it "keeps a plain string value unchanged" do
    reference = Lutaml::Lml::Types::Reference

    expect(reference.cast("cat1")).to eq("cat1")
    expect(reference.cast("reference" => "cat1")).to eq("cat1")
    expect(reference.cast(reference: "cat1")).to eq("cat1")
  end

  it "compiles the real-world IHO reference collection" do
    compiled = compile(
      File.read(File.expand_path("../../fixtures/lml/iho_s102_check.lml", __dir__)),
    )

    prerequisites = compiled["ValidationCheck"].attributes[:prerequisites]
    expect(prerequisites.type).to be(Lutaml::Lml::Types::Reference)
    expect(prerequisites).to be_collection
  end
end
