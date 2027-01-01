# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# A class-level mapper bound to a plain data class (`model DataClass`)
# parses to and serializes from DataClass instances, not instances of the
# Serializable declaring the mapping (relaton's Bib::Bibdata / ItemData
# shape). The plan serializer's rule and transformation lookups must use
# the plan's declared model class; a nested value of a delegated class
# resolves its child plan through the row's declared type; and an ordered
# or namespaced delegated mapping, or a nested value carrying residue
# complement, falls back to the interpretive writer unchanged.
module DelegatedModelPlanSpec
  # Opts the plan compiler out (`element_with_raw`): any parent row
  # pointing at it becomes :child_deferred.
  class Note < Lutaml::Model::Serializable
    attribute :content, :string

    xml do
      root "note"
      map_all to: :content
    end
  end

  class ItemData
    attr_accessor :id, :title, :note

    class << self
      attr_accessor :schema_version
    end
    self.schema_version = "v1"

    def initialize(id: nil, title: nil, note: nil)
      @id = id
      @title = title
      @note = note
    end

    def schema_version
      self.class.schema_version
    end
  end

  class Item < Lutaml::Model::Serializable
    model ItemData
    attribute :id, :string
    attribute :schema_version, :string, method: :get_schema_version
    attribute :title, :string
    attribute :note, Note

    def get_schema_version = ItemData.schema_version

    xml do
      root "item"
      map_attribute "id", to: :id
      map_attribute "schema-version", to: :schema_version,
                                      render_default: true
      map_element "title", to: :title
      map_element "note", to: :note
    end
  end

  class EntryData
    attr_accessor :label, :note

    def initialize(label: nil, note: nil)
      @label = label
      @note = note
    end
  end

  class Entry < Lutaml::Model::Serializable
    model EntryData
    attribute :label, :string
    attribute :note, Note

    xml do
      root "entry"
      map_element "label", to: :label
      map_element "note", to: :note
    end
  end

  class Holder < Lutaml::Model::Serializable
    attribute :entries, Entry, collection: true

    xml do
      root "holder"
      map_element "entry", to: :entries
    end
  end

  DelegatedNs = Class.new(Lutaml::Xml::Namespace) do
    uri "http://example.com/delegated"
    prefix_default "d"
  end

  class NsData
    attr_accessor :value

    def initialize(value: nil)
      @value = value
    end
  end

  class NsMapper < Lutaml::Model::Serializable
    model NsData
    attribute :value, :string

    xml do
      root "root"
      namespace DelegatedNs
      map_element "value", to: :value
    end
  end

  class OrderedData
    attr_accessor :title, :body

    def initialize(title: nil, body: nil)
      @title = title
      @body = body
    end
  end

  class OrderedMapper < Lutaml::Model::Serializable
    model OrderedData
    attribute :title, :string
    attribute :body, :string

    xml do
      root "ordered"
      ordered
      map_element "title", to: :title
      map_element "body", to: :body
    end
  end

  class Leaf < Lutaml::Model::Serializable
    attribute :known, :string

    xml do
      root "leaf"
      map_element "known", to: :known
    end
  end

  class LeafHolder < Lutaml::Model::Serializable
    attribute :leaves, Leaf, collection: true

    xml do
      root "leaf-holder"
      map_element "leaf", to: :leaves
    end
  end

  # A raw `map_all` child that still compiles to a nested plan (relaton's
  # Bib::Title shape): its content is captured by the plan's raw row.
  class RawTitle < Lutaml::Model::Serializable
    attribute :content, :string
    attribute :type, :string

    xml do
      map_attribute "type", to: :type
      map_all to: :content
    end
  end

  class BibData
    attr_accessor :type, :title

    def initialize(type: nil, title: nil)
      @type = type
      @title = Array(title)
    end
  end

  class Bib < Lutaml::Model::Serializable
    model BibData
    attribute :type, :string
    attribute :title, RawTitle, collection: true
    attribute :schema_version, :string, method: :get_schema_version

    def get_schema_version = "v1"

    xml do
      root "bib"
      map_attribute "type", to: :type
      map_element "title", to: :title
    end
  end

  class BibHolder < Lutaml::Model::Serializable
    attribute :bib, Bib

    xml do
      root "doc"
      map_element "bib", to: :bib
    end
  end
end

RSpec.describe "delegated model instances on the XML plan lane" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
    DelegatedModelPlanSpec::ItemData.schema_version = "v1"
  end

  let(:register) { Lutaml::Model::Config.default_register }

  def compile(klass)
    Lutaml::Xml::Leptris::PlanCompiler.compile(klass, register)
  end

  def interpretive
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    yield
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  it "compiles the delegated root mapping and serializes its derived " \
     "attribute and deferred child" do
    plan = compile(DelegatedModelPlanSpec::Item)
    expect(plan).not_to be_nil
    expect(plan[:rows].map { |row| [row[0].name, row[2]] }).to include(
      ["title", :scalar], ["note", :child_deferred]
    )
    expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)).to be(true)

    data = DelegatedModelPlanSpec::ItemData.new(
      id: "i1", title: "T",
      note: DelegatedModelPlanSpec::Note.new(content: "hello")
    )
    out = Lutaml::Xml::Leptris::PlanSerializer.call(data, plan, register)

    expect(out).to include('schema-version="v1"', "<title>T</title>",
                           "<note>hello</note>")
    expect(DelegatedModelPlanSpec::Item.to_xml(data)).to eq(
      interpretive { DelegatedModelPlanSpec::Item.to_xml(data) },
    )
  end

  it "reads the delegated attribute's value on every render" do
    data = DelegatedModelPlanSpec::ItemData.new(id: "i1")
    expect(DelegatedModelPlanSpec::Item.to_xml(data)).to include(
      'schema-version="v1"',
    )

    DelegatedModelPlanSpec::ItemData.schema_version = "v2"
    expect(DelegatedModelPlanSpec::Item.to_xml(data)).to include(
      'schema-version="v2"',
    )
    expect(DelegatedModelPlanSpec::Item.to_xml(data)).to eq(
      interpretive { DelegatedModelPlanSpec::Item.to_xml(data) },
    )
  end

  it "serializes a nested delegated value through its declared type" do
    plan = compile(DelegatedModelPlanSpec::Holder)
    expect(plan).not_to be_nil
    expect(plan[:rows].map { |row| row[2] }).to eq([:nested])
    expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)).to be(true)

    holder = DelegatedModelPlanSpec::Holder.new(entries: [
                                                  DelegatedModelPlanSpec::EntryData.new(
                                                    label: "A",
                                                    note: DelegatedModelPlanSpec::Note.new(
                                                      content: "n1",
                                                    ),
                                                  ),
                                                  DelegatedModelPlanSpec::EntryData.new(
                                                    label: "B",
                                                  ),
                                                ])
    direct = Lutaml::Xml::Leptris::PlanSerializer.call(holder, plan, register)

    expect(direct).to include(
      "<label>A</label>", "<note>n1</note>", "<label>B</label>"
    )
    expect(holder.to_xml).to eq(direct)
    expect(holder.to_xml).to eq(interpretive { holder.to_xml })
  end

  it "keeps an ordered delegated mapping on the interpretive writer" do
    plan = compile(DelegatedModelPlanSpec::OrderedMapper)
    expect(plan).not_to be_nil
    expect(plan[:ordered]).to be(true)

    data = DelegatedModelPlanSpec::OrderedData.new(title: "t", body: "b")
    expect(Lutaml::Xml::Leptris::PlanSerializer.call(data, plan, register))
      .to be_nil
    expect(DelegatedModelPlanSpec::OrderedMapper.to_xml(data)).to eq(
      interpretive { DelegatedModelPlanSpec::OrderedMapper.to_xml(data) },
    )
  end

  it "keeps a namespaced delegated mapping on the interpretive writer" do
    plan = compile(DelegatedModelPlanSpec::NsMapper)
    expect(plan).not_to be_nil

    data = DelegatedModelPlanSpec::NsData.new(value: "x")
    expect(Lutaml::Xml::Leptris::PlanSerializer.call(data, plan, register))
      .to be_nil
    out = DelegatedModelPlanSpec::NsMapper.to_xml(data)
    expect(out).to include("http://example.com/delegated")
    expect(out).to eq(
      interpretive { DelegatedModelPlanSpec::NsMapper.to_xml(data) },
    )
  end

  it "keeps the interpretive writer for a nested value carrying residue" do
    parsed = DelegatedModelPlanSpec::Entry.from_xml(
      "<entry><label>a</label><extra>x</extra></entry>",
    )
    expect(parsed.complement&.merge_required?).to be(true)

    holder = DelegatedModelPlanSpec::Holder.new(entries: [parsed])
    expect(holder.to_xml).to include("<extra>x</extra>")
    expect(holder.to_xml).to eq(interpretive { holder.to_xml })
  end

  it "keeps the interpretive writer for a serializable nested residue" do
    leaf = DelegatedModelPlanSpec::Leaf.from_xml(
      "<leaf><known>a</known><extra>x</extra></leaf>",
    )
    expect(leaf.complement&.merge_required?).to be(true)

    holder = DelegatedModelPlanSpec::LeafHolder.new(leaves: [leaf])
    expect(holder.to_xml).to include("<extra>x</extra>")
    expect(holder.to_xml).to eq(interpretive { holder.to_xml })
  end

  it "keeps the interpretive writer for a delegated root carrying residue" do
    parsed = DelegatedModelPlanSpec::Item.from_xml(
      '<item id="i1"><extra>x</extra></item>',
    )
    expect(parsed.complement&.merge_required?).to be(true)

    expect(DelegatedModelPlanSpec::Item.to_xml(parsed)).to include("<extra>x</extra>")
    expect(DelegatedModelPlanSpec::Item.to_xml(parsed)).to eq(
      interpretive { DelegatedModelPlanSpec::Item.to_xml(parsed) },
    )
  end

  it "hydrates a nested delegated mapping into its declared model class " \
     "with raw child content" do
    xml = <<~XML
      <doc><bib type="standard"><title type="main">hello title</title><title type="title-intro">intro</title></bib></doc>
    XML

    doc = DelegatedModelPlanSpec::BibHolder.from_xml(xml)

    expect(doc.bib).to be_a(DelegatedModelPlanSpec::BibData)
    expect(doc.bib.type).to eq("standard")
    expect(doc.bib.title.map(&:class)).to all(
      eq(DelegatedModelPlanSpec::RawTitle),
    )
    expect(doc.bib.title.map(&:content)).to eq(["hello title", "intro"])
    expect(doc.to_xml).to include(
      '<bib type="standard">',
      '<title type="main">hello title</title>',
      '<title type="title-intro">intro</title>',
    )

    slow = interpretive { DelegatedModelPlanSpec::BibHolder.from_xml(xml) }
    expect(doc.to_xml).to eq(slow.to_xml)
  end
end
