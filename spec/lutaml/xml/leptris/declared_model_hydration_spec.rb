# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# A mapping class carrying `model DataClass` compiles for serialization but
# hydrates interpretively (#1208). The regression this pins: a derived
# (`method:`) attribute on such a class (Relaton's Bibdata -> ItemData) used
# to opt the whole model out of plan compilation; once derived attributes
# compiled, the child hydrated through the plan as the declaring class, and
# an unmapped child element anywhere in its subtree (the presentation XML's
# `<fmt-identifier>` under a Relaton subdivision) recorded
# `:complement_unknown_children` and sent the whole document to the
# interpretive lane after compiling, parsing and scanning it.
#
# Also pins the type-only (`map_all`) opt-out: its compiled raw row matched
# no element, so the plan lane silently hydrated `content` nil.
module DeclaredModelHydrationSpec
  FALLBACK_CLAUSES = %i[
    complement_unknown_children
    complement_comments
    complement_processing_instructions
    complement_text_residue
    complement_document_residue
    complement_namespace_additions
    complement_nested_residue
    complement_prefix_spelling
  ].freeze

  class BibdataData
    attr_accessor :title, :contributor

    def schema_version
      "v1"
    end
  end

  # A type-only marked-up string: map_all with no declared root element.
  class LocalizedTitle < Lutaml::Model::Serializable
    attribute :content, :string
    attribute :language, :string

    xml do
      map_attribute "language", to: :language
      map_all to: :content
    end
  end

  class Subdivision < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :identifier, :string

    xml do
      root "subdivision"
      map_element "name", to: :name
      map_element "identifier", to: :identifier
    end
  end

  class Organization < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :subdivision, Subdivision, collection: true

    xml do
      root "organization"
      map_element "name", to: :name
      map_element "subdivision", to: :subdivision
    end
  end

  class Contributor < Lutaml::Model::Serializable
    attribute :organization, Organization

    xml do
      root "contributor"
      map_element "organization", to: :organization
    end
  end

  class Bibdata < Lutaml::Model::Serializable
    model BibdataData

    attribute :schema_version, :string, method: :get_schema_version
    attribute :title, LocalizedTitle, collection: true
    attribute :contributor, Contributor, collection: true

    xml do
      root "bibdata"
      map_attribute "schema-version", to: :schema_version,
                                      render_default: true
      map_element "title", to: :title
      map_element "contributor", to: :contributor
    end

    def get_schema_version
      "v1"
    end
  end

  class Root < Lutaml::Model::Serializable
    attribute :bibdata, Bibdata
    attribute :docnumber, :string

    xml do
      element "metanorma"
      map_element "bibdata", to: :bibdata
      map_element "docnumber", to: :docnumber
    end
  end

  class EntryData
    attr_accessor :label
  end

  class EntryMapper < Lutaml::Model::Serializable
    model EntryData

    attribute :label, :string

    xml do
      root "entry"
      map_element "label", to: :label
    end
  end

  class EntryHolder < Lutaml::Model::Serializable
    attribute :entries, EntryMapper, collection: true

    xml do
      root "holder"
      map_element "entry", to: :entries
    end
  end

  class RawContent < Lutaml::Model::Serializable
    attribute :content, :string

    xml do
      map_all_content to: :content
    end
  end

  class RawContentHolder < Lutaml::Model::Serializable
    attribute :body, RawContent

    xml do
      root "holder"
      map_element "body", to: :body
    end
  end
end

RSpec.describe "declared model and type-only raw children on the XML plan lane" do
  around do |example|
    previous_stats = ENV.fetch("PLAN_COMPILE_STATS", nil)
    previous_fast = Lutaml::Model::Config.instance.xml_plan_fast_path
    ENV["PLAN_COMPILE_STATS"] = "1"
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast
    ENV["PLAN_COMPILE_STATS"] = previous_stats
  end

  let(:register) { Lutaml::Model::Config.default_register }
  let(:pdfa_options) do
    { declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0 }
  end
  let(:clean_xml) do
    "<metanorma><bibdata><title language=\"en\">The Title</title>" \
      "<contributor><organization><name>ISO</name>" \
      "<subdivision><name>TC 184</name>" \
      "<identifier>TC 184</identifier></subdivision>" \
      "</organization></contributor></bibdata>" \
      "<docnumber>10303</docnumber></metanorma>"
  end
  let(:residue_xml) do
    "<metanorma><bibdata><title language=\"en\">The Title</title>" \
      "<contributor><organization><name>ISO</name>" \
      "<subdivision><name>TC 184</name>" \
      "<identifier>TC 184</identifier>" \
      "<fmt-identifier><tt><semx>TC 184</semx></tt></fmt-identifier>" \
      "</subdivision></organization></contributor></bibdata>" \
      "<docnumber>10303</docnumber></metanorma>"
  end

  def compile(klass)
    Lutaml::Xml::Leptris::PlanCompiler.compile(klass, register)
  end

  def parse_interpretively(klass, xml)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    klass.from_xml(xml)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def format_interpretively(klass, instance, **options)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    klass.to_xml(instance, **options)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def plan_stats
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats
  end

  def fallback_clauses
    plan_stats.keys & DeclaredModelHydrationSpec::FALLBACK_CLAUSES
  end

  it "compiles the derived attribute and keeps the delegated child plan " \
     "for serialization" do
    root_plan = compile(DeclaredModelHydrationSpec::Root)
    bib_plan = compile(DeclaredModelHydrationSpec::Bibdata)

    expect(root_plan[:rows].map { |row| [row[0].name, row[2]] }).to include(
      ["bibdata", :nested], ["docnumber", :scalar]
    )
    expect(bib_plan).not_to be_nil
    expect(bib_plan[:rows].map { |row| [row[0].name, row[2]] }).to include(
      ["title", :child_deferred], ["contributor", :nested]
    )
    expect(bib_plan[:declared_model])
      .to equal(DeclaredModelHydrationSpec::BibdataData)
    expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(bib_plan))
      .to be(true)
    expect(plan_stats).not_to include(:derived)
  end

  it "hydrates the declared model class on the plan lane" do
    model = DeclaredModelHydrationSpec::Root.from_xml(clean_xml)

    expect(model).to be_an_instance_of(DeclaredModelHydrationSpec::Root)
    expect(model.bibdata)
      .to be_an_instance_of(DeclaredModelHydrationSpec::BibdataData)
    expect(model.bibdata.title.first)
      .to be_an_instance_of(DeclaredModelHydrationSpec::LocalizedTitle)
    expect(model.bibdata.title.first.content).to eq("The Title")
    expect(model.docnumber).to eq("10303")
    expect(fallback_clauses).to be_empty
  end

  it "keeps the plan lane when the delegated child carries an unmapped " \
     "child element" do
    model = DeclaredModelHydrationSpec::Root.from_xml(residue_xml)

    expect(model.bibdata)
      .to be_an_instance_of(DeclaredModelHydrationSpec::BibdataData)
    expect(model.bibdata.title.first.content).to eq("The Title")
    expect(model.to_xml).to include("<fmt-identifier>", "TC 184")
    expect(fallback_clauses).to be_empty
    expect(DeclaredModelHydrationSpec::Root.xml_plan_fast_path(residue_xml, {}))
      .to be_an_instance_of(DeclaredModelHydrationSpec::Root)
  end

  it "does not scan residue inside a declared-model child subtree" do
    plan = compile(DeclaredModelHydrationSpec::Root)
    document = Leptris::XML.parse(residue_xml)
    report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

    expect(report.residue?).to be(false)
    expect(report.clauses).to be_empty
    expect(report.child_complements).to be_empty
  end

  it "refuses the native XML hydration plan for a declared-model child" do
    skip "native XML plan lane unavailable" unless
      Lutaml::Native.respond_to?(:xml_plan_compatible?) &&
        Lutaml::Native.xml_plan_compatible?

    lane = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      Lutaml::Model::Config.native_kv_lane = :native
      Lutaml::Model::Config.native_strict = false
      Lutaml::Model::Config.native_kv_min_nodes = 0
      Lutaml::Model::Config.native_kv_min_bytes = 0

      native = Lutaml::Native.hydrate_xml_source(
        DeclaredModelHydrationSpec::Root, register, clean_xml, {}
      )

      expect(native).to equal(Lutaml::Native::NOT_HANDLED)
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
      Lutaml::Native.clear_cached_plans!
    end
  end

  it "round-trips a delegated subtree with an unmapped child byte-identically" do
    fast = DeclaredModelHydrationSpec::Root.from_xml(residue_xml)
    slow = parse_interpretively(
      DeclaredModelHydrationSpec::Root, residue_xml
    )

    fast.docnumber = "99999"
    slow.docnumber = "99999"
    expect(fast.to_xml).to eq(slow.to_xml)
  end

  it "hydrates a nested delegated child as the declared model class" do
    xml = "<holder><entry><label>A</label></entry>" \
          "<entry><label>B</label></entry></holder>"
    fast = DeclaredModelHydrationSpec::EntryHolder.from_xml(xml)
    slow = parse_interpretively(
      DeclaredModelHydrationSpec::EntryHolder, xml
    )

    expect(fast.entries.map(&:class)).to eq(
      [DeclaredModelHydrationSpec::EntryData,
       DeclaredModelHydrationSpec::EntryData],
    )
    expect(fast.entries.map(&:label)).to eq(%w[A B])
    expect(fast.entries.map(&:class)).to eq(slow.entries.map(&:class))
    expect(fast.to_xml).to eq(slow.to_xml)
    expect(fallback_clauses).to be_empty
  end

  it "serializes a delegated model through the plan lane byte-identically" do
    bib_plan = compile(DeclaredModelHydrationSpec::Bibdata)
    clean = DeclaredModelHydrationSpec::Root.from_xml(clean_xml)
    data = clean.bibdata
    model = DeclaredModelHydrationSpec::Bibdata

    fast_out = model.to_xml(data, **pdfa_options)
    slow_out = format_interpretively(model, data, **pdfa_options)
    plan_lane_out = model.xml_plan_fast_serialize(data, pdfa_options)
    direct_out = Lutaml::Xml::Leptris::PlanSerializer.call(
      data, bib_plan, register, pretty: false, options: pdfa_options
    )

    expect(plan_lane_out).not_to be_nil
    expect(plan_lane_out).to eq(direct_out)
    expect(direct_out).not_to be_nil
    expect(fast_out).to include('schema-version="v1"')
    expect(fast_out).to include("The Title")
    expect(fast_out).to eq(slow_out)
    expect(fast_out).to eq(direct_out)
  end

  it "opts a type-only map_all child out of plan compilation" do
    leaf_plan = compile(DeclaredModelHydrationSpec::RawContent)
    holder_plan = compile(DeclaredModelHydrationSpec::RawContentHolder)

    expect(leaf_plan).to be_nil
    expect(holder_plan[:rows].map { |row| [row[0].name, row[2]] })
      .to eq([["body", :child_deferred]])
    expect(plan_stats).to include(:element_with_raw)
  end

  it "preserves a type-only map_all child's content on the plan lane" do
    xml = "<holder><body>Hello <b>world</b></body></holder>"
    fast = DeclaredModelHydrationSpec::RawContentHolder.from_xml(xml)
    slow = parse_interpretively(
      DeclaredModelHydrationSpec::RawContentHolder, xml
    )

    expect(fast.body.content).to eq("Hello <b>world</b>")
    expect(fast.body.content).to eq(slow.body.content)
    expect(fast.to_xml).to eq(slow.to_xml)
    expect(fallback_clauses).to be_empty
  end
end
