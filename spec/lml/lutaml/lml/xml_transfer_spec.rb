# frozen_string_literal: true

require "spec_helper"
require "nokogiri"
require "lutaml/lml"
require_relative "../../support/lml_transfer_support"
require_relative "../../support/populated_lml_graph"

RSpec.describe "LML XML transfer" do
  include LmlTransferSupport

  let(:transfer_namespace) { Lutaml::Lml::TransferXmlNamespace }

  def parse(source)
    Lutaml::Lml.parse_document(source)
  end

  def transfer(document)
    Lutaml::Lml::Document.from_xml(document.to_xml)
  end

  describe "a declared model" do
    let(:source) do
      <<~LML
        lml "1.0"

        models Shop version "2.0.0" {
          namespace ShopNs {
            uri "https://example.org/shop"
            prefix "shop"
          }

          class Item < Base {
            ** a class comment
            definition "a thing for sale"
            attribute price, Float { cardinality 0..n }
            attribute kind, String { values { "a", "b" } }
            attribute sku, String { pattern /a[0-9]+/ }
            attribute note, String { default: "none" }
          }

          enum Grade {
            definition "quality"
            value "good" {
              definition "member"
            }
            value ok
          }

          package Stock {
            class Bin { attribute x, String }
            enum Size { value "s" }
          }
        }
      LML
    end
    let(:document) { parse(source) }
    let(:xml) { document.to_xml }

    it "renders the LML root with its preferred prefix and version attribute" do
      root = Nokogiri::XML(xml).root

      expect(root.name).to eq("document")
      expect(root.namespace.href).to eq(transfer_namespace.uri)
      expect(root.namespace.prefix).to eq(transfer_namespace.prefix_default)
      expect(root.attribute("lml_version").value).to eq("1.0")
      expect(root.attribute("lml_version").namespace).to be_nil
    end

    it "parses back to the identical document graph" do
      expect(graph(transfer(document))).to eq(graph(document))
    end

    it "accepts a different prefix for the same namespace" do
      alternate_xml = document.to_xml(prefix: "other")
      reloaded = Lutaml::Lml::Document.from_xml(alternate_xml)

      expect(Nokogiri::XML(alternate_xml).root.namespace.prefix).to eq("other")

      expect(graph(reloaded)).to eq(graph(document))
    end

    it "accepts the default namespace" do
      default_xml = document.to_xml(prefix: false)
      reloaded = Lutaml::Lml::Document.from_xml(default_xml)

      expect(Nokogiri::XML(default_xml).root.namespace.prefix).to be_nil

      expect(graph(reloaded)).to eq(graph(document))
    end
  end

  it "preserves a declared model version when the name starts with a digit" do
    document = parse(<<~LML)
      lml "1.0"
      models 2024Model version "1.0" {
        class A {}
      }
    LML
    reloaded = transfer(document)

    expect(document.model_versions).to eq("2024Model" => "1.0")
    expect(reloaded.model_versions).to eq(document.model_versions)
    expect(graph(reloaded)).to eq(graph(document))
  end

  [true, false, "other"].each do |prefix|
    it "preserves model version names as data with XML prefix #{prefix.inspect}" do
      versions = { "My Model" => "1", "2024Model" => "1.0",
                   'A & "B" <C>' => "2&3", "ns:Model" => "" }
      document = Lutaml::Lml::Document.new(model_versions: versions)
      xml = document.to_xml(prefix: prefix)
      reloaded = Lutaml::Lml::Document.from_xml(xml)
      entries = Nokogiri::XML(xml).xpath(
        "/transfer:document/transfer:model_versions/transfer:version",
        "transfer" => transfer_namespace.uri,
      )

      expect(entries.map { |entry| entry["name"] }).to eq(versions.keys)
      expect(reloaded.model_versions).to eq(versions)
      expect(graph(reloaded)).to eq(graph(document))
    end
  end

  it "preserves an empty default string in a declared attribute" do
    document = parse(<<~LML)
      lml "1.0"
      models M {
        class A {
          attribute description, String { default: "" }
        }
      }
    LML

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "preserves the version map default and canonical output without a version clause" do
    path = File.expand_path("../../fixtures/rs3001/04_attribute_definition_form.lml", __dir__)
    document = parse(File.read(path))
    reloaded = transfer(document)

    expect(graph(reloaded)).to eq(graph(document))
    expect(reloaded.model_versions).to eq({})
    expect(Lutaml::Formatter::Canonical.new(reloaded).render)
      .to eq(Lutaml::Formatter::Canonical.new(document).render)
  end

  it "preserves a top-level list of maps in an attribute literal" do
    document = Lutaml::Lml::Document.new(
      classes: [{ name: "A", attributes: [{ name: "a", value: [{ "z" => 1 }] }] }],
    )

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "preserves an empty literal array on a data type attribute" do
    document = Lutaml::Lml::Document.new(
      data_types: [{ name: "Record", attributes: [{ name: "items", value: [] }] }],
    )

    expect(graph(transfer(document))).to eq(graph(document))
  end

  [[], [""], ["before", "", "after"]].each do |comments|
    it "preserves document comments #{comments.inspect}" do
      document = Lutaml::Lml::Document.new(comments: comments)

      expect(graph(transfer(document))).to eq(graph(document))
    end
  end

  it "preserves a lone empty require path in a parsed document" do
    document = parse(<<~LML)
      lml "1.0"
      require ""
      models M {
        class A {}
      }
    LML

    expect(document.requires).to eq([""])
    reloaded = transfer(document)
    expect(reloaded.requires).to eq([""])
    expect(graph(reloaded)).to eq(graph(document))
  end

  it "preserves a lone empty include path in a constructed document" do
    document = Lutaml::Lml::Document.new(include_paths: [""])

    reloaded = transfer(document)
    expect(reloaded.include_paths).to eq([""])
    expect(graph(reloaded)).to eq(graph(document))
  end

  it "preserves a lone empty allowed value in a declared attribute" do
    document = parse(<<~LML)
      lml "1.0"
      models M {
        class A {
          attribute kind, String { values { "" } }
        }
      }
    LML

    expect(graph(transfer(document))).to eq(graph(document))
  end

  {
    "class comment" => { classes: [{ name: "A", comments: [""] }] },
    "group value" => { groups: [{ id: "g", values: [""] }] },
    "view filter entity name" => { show_filter: { entity_names: [""] } },
    "class stereotype" => { classes: [{ name: "A", stereotype: [""] }] },
    "data type stereotype" => { data_types: [{ name: "D", stereotype: [""] }] },
    "operation stereotype" => {
      classes: [{ name: "A", operations: [{ name: "o", stereotype: [""] }] }],
    },
    "attribute stereotype" => {
      classes: [{ name: "A", attributes: [{ name: "a", stereotype: [""] }] }],
    },
    "class nested classifier" => { classes: [{ name: "A", nested_classifier: [""] }] },
    "data type nested classifier" => { data_types: [{ name: "D", nested_classifier: [""] }] },
    "package contents entry" => { packages: [{ name: "P", contents: [""] }] },
    "association stereotype" => { associations: [{ name: "A", stereotype: [""] }] },
    "constraint stereotype" => {
      classes: [{ name: "A", constraints: [{ name: "C", stereotype: [""] }] }],
    },
    "diagram stereotype" => { diagrams: [{ name: "D", stereotype: [""] }] },
    "enum stereotype" => { enums: [{ name: "E", stereotype: [""] }] },
    "package stereotype" => { packages: [{ name: "P", stereotype: [""] }] },
    "primitive stereotype" => { primitives: [{ name: "P", stereotype: [""] }] },
  }.each do |entry, attributes|
    it "preserves a lone empty #{entry}" do
      document = Lutaml::Lml::Document.new(**attributes)

      expect(graph(transfer(document))).to eq(graph(document))
    end
  end

  it "preserves declared enum member fields" do
    document = parse(<<~LML)
      lml "1.0"
      models M {
        enum Stage {
          member_fields { abbreviation String }
          draft { abbreviation = "WD" }
        }
      }
    LML

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "preserves an association action" do
    document = Lutaml::Lml::Document.new(
      associations: [{ owner_end: "A", member_end: "B", action: { verb: "x", direction: "forward" } }],
    )

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "preserves members, types and view settings on a constructed document" do
    document = Lutaml::Lml::Document.new(
      classes: [{
        name: "Item",
        constraints: [{ name: "Available" }],
        operations: [{ name: "reserve", owned_parameter: [{ name: "amount", type: "Integer" }] }],
        associations: [{ member_end: "Stock", member_end_cardinality: { min: "0", max: "n" } }],
      }],
      data_types: [{
        name: "Stock",
        attributes: [{ name: "codes", value: [1, "1", false] }],
      }],
      primitives: [{ name: "Code" }],
      groups: [{ id: "outer", groups: [{ id: "inner" }] }],
      fidelity: { hideMembers: false, hideOtherClasses: true },
      diagrams: [{ name: "Inventory" }],
      view_imports: [{ path: "stock.lml" }],
      show_filter: { entity_names: %w[Item Stock] },
      hide_filter: { entity_names: ["Code"] },
    )

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "round-trips every LML document field in one populated graph" do
    document = Lutaml::Lml::Document.new(**PopulatedLmlGraph.attributes)

    expect(graph(transfer(document))).to eq(graph(document))
  end

  it "preserves structured references through XML transfer" do
    document = parse(<<~LML)
      lml "1.0"
      instances Glazes {
        GlazeFormula "blue" {
          studio = ref:(Studios.paris)
        }
      }
    LML

    reloaded = transfer(document)
    attr = reloaded.instances.instances.first.attributes.first

    expect(attr.reference).to be_a(Lutaml::Lml::Reference)
    expect(attr.reference.path).to eq("Studios.paris")
    expect(graph(reloaded)).to eq(graph(document))
  end

  it "preserves serialization mappings, grammar blocks, and reference models" do
    ref = Lutaml::Lml::Reference.new(path: "Catalog.item")
    expect(Lutaml::Lml::Reference.from_xml(ref.to_xml).path).to eq("Catalog.item")

    document = parse(<<~LML)
      lml "1.0"
      models M {
        namespace Ns {
          uri "urn:example:ns"
          prefix "ns"
        }
        class Thing {
          attribute name, String
        }
      }
      mapping xml Thing {
        element "thing"
        namespace Ns
        map_element "wire" name
      }
      grammar ini {
        source "ini.parg"
        root main
        rule section -> Thing
        put sections "[{name}]\\n"
      }
    LML

    reloaded = transfer(document)
    expect(graph(reloaded)).to eq(graph(document))
    expect(reloaded.serialization_mappings.first.rules.first.wire).to eq("wire")
    expect(reloaded.grammars.first.put_templates).to eq("sections" => "[{name}]\n")
  end

  describe "the full RS 3001 corpus" do
    corpus = Dir[File.expand_path("../../fixtures/rs3001/*.lml", __dir__)]
    corpus.each do |path|
      it "round-trips #{File.basename(path, '.lml')}" do
        document = parse(File.read(path))

        expect(graph(transfer(document))).to eq(graph(document))
      end
    end
  end
end
