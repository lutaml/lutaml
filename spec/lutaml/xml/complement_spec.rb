# frozen_string_literal: true

require "spec_helper"
require "canon"
require_relative "../../sota/support/lens_laws"

# SOTA Rung 1 — first-class Complement.
#
# One Complement per model instance carries the document's unmodeled
# residue (unknown children, text/comment/PI residue, namespaces seen
# and prefix spellings, document-level residue). Parse yields model +
# complement; put merges them — never replaces — while edits to the
# model project and programmatic appends/namespace additions survive.
module ComplementSpec
  class Record < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :tags, :string, collection: true

    xml do
      element "record"
      map_element "title", to: :title
      map_element "tag", to: :tags
    end
  end

  class MarkedUpText < Lutaml::Model::Serializable
    attribute :content, :string

    xml do
      element "formattedref"
      map_all to: :content
    end
  end

  class OrderedRecord < Lutaml::Model::Serializable
    attribute :alpha, :string
    attribute :items, :string, collection: true
    attribute :omega, :string

    xml do
      element "container"
      ordered
      map_element "alpha", to: :alpha
      map_element "item", to: :items
      map_element "omega", to: :omega
    end
  end

  class PrefixedNamespace < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:complement:prefixed"
    prefix_default "ex"
    element_form_default :qualified
  end

  class PrefixedRecord < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "record"
      namespace PrefixedNamespace
      map_element "title", to: :title
    end
  end

  class OscalNamespace < Lutaml::Xml::W3c::XmlNamespace
    uri "http://csrc.nist.gov/ns/oscal/1.0"
    element_form_default :qualified
  end

  # Minimal OSCAL Catalog view: the uuid attribute is modeled; the
  # metadata/group/control subtree is unmodeled residue carried by the
  # complement across the edit + put cycle.
  class OscalCatalog < Lutaml::Model::Serializable
    attribute :uuid, :string

    xml do
      element "catalog"
      namespace OscalNamespace
      map_attribute "uuid", to: :uuid
    end
  end

  class CustomPropertiesNamespace < Lutaml::Xml::W3c::XmlNamespace
    uri "http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
    element_form_default :qualified
  end

  class VariantTypesNamespace < Lutaml::Xml::W3c::XmlNamespace
    uri "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"
    prefix_default "vt"
    element_form_default :qualified
  end

  class VtLpwstr < Lutaml::Model::Serializable
    attribute :value, :string

    xml do
      element "lpwstr"
      namespace VariantTypesNamespace
      map_content to: :value
    end
  end

  class CustomProperty < Lutaml::Model::Serializable
    attribute :fmtid, :string
    attribute :pid, :integer
    attribute :name, :string
    attribute :lpwstr, VtLpwstr

    xml do
      element "property"
      namespace CustomPropertiesNamespace
      map_attribute "fmtid", to: :fmtid
      map_attribute "pid", to: :pid
      map_attribute "name", to: :name
      map_element "lpwstr", to: :lpwstr
    end
  end

  class CustomProperties < Lutaml::Model::Serializable
    attribute :properties, CustomProperty, collection: true

    xml do
      element "Properties"
      namespace CustomPropertiesNamespace
      map_element "property", to: :properties
    end
  end

  class KvDoc < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map "name", to: :name
    end
  end

  class NestedChild < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "child"
      map_element "name", to: :name
    end
  end

  class NestedHolder < Lutaml::Model::Serializable
    attribute :child, NestedChild

    xml do
      element "holder"
      map_element "child", to: :child
    end
  end

  # The newsmlg2 LISTING_24 shape (lutaml/lutaml#1941): one container
  # element whose children come from several collection attributes, where
  # the residue sits inside the members — a text run in a newsItem, and
  # itemRef children the packageItem model does not map.
  class ListingNewsItem < Lutaml::Model::Serializable
    attribute :guid, :string

    xml do
      element "newsItem"
      map_attribute "guid", to: :guid
    end
  end

  class ListingPackageItem < Lutaml::Model::Serializable
    attribute :guid, :string

    xml do
      element "packageItem"
      map_attribute "guid", to: :guid
    end
  end

  class ListingItemSet < Lutaml::Model::Serializable
    attribute :news_items, ListingNewsItem, collection: true
    attribute :package_items, ListingPackageItem, collection: true

    xml do
      element "itemSet"
      map_element "newsItem", to: :news_items
      map_element "packageItem", to: :package_items
    end
  end

  class ListingMessage < Lutaml::Model::Serializable
    attribute :item_set, ListingItemSet

    xml do
      element "newsMessage"
      map_element "itemSet", to: :item_set
    end
  end

  # The sts-ruby <fig>/<graphic> shape: an unordered child holding a PI
  # (<?isoimg-id ...?>) under an ordered parent.
  class PiGraphic < Lutaml::Model::Serializable
    attribute :href, :string

    xml do
      element "graphic"
      map_attribute "href", to: :href
    end
  end

  class PiFigure < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :graphic, PiGraphic, collection: true

    xml do
      element "fig"
      ordered
      map_element "label", to: :label
      map_element "graphic", to: :graphic
    end
  end

  # The card's own repro (sts-ruby #1977): an ordered child holding a PI,
  # under a parent with and without `ordered`.
  class PiOrderedChild < Lutaml::Model::Serializable
    attribute :href, :string

    xml do
      element "child"
      ordered
      map_attribute "href", to: :href
    end
  end

  class PiOrderedParent < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :child, PiOrderedChild

    xml do
      element "parent"
      ordered
      map_element "label", to: :label
      map_element "child", to: :child
    end
  end

  class PiPlainParent < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :child, PiOrderedChild

    xml do
      element "parent"
      map_element "label", to: :label
      map_element "child", to: :child
    end
  end

  class PiNote < Lutaml::Model::Serializable
    attribute :lang, :string

    xml do
      element "note"
      map_attribute "lang", to: :lang
    end
  end

  class PiOrderedHolder < Lutaml::Model::Serializable
    attribute :note, PiNote

    xml do
      element "child"
      ordered
      map_element "note", to: :note
    end
  end

  class PiHolderParent < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :child, PiOrderedHolder

    xml do
      element "parent"
      map_element "label", to: :label
      map_element "child", to: :child
    end
  end

  class PiOrderedHolderParent < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :child, PiOrderedHolder

    xml do
      element "parent"
      ordered
      map_element "label", to: :label
      map_element "child", to: :child
    end
  end

  # A three-level chain whose every level can own comment or processing
  # instruction residue.
  class ResidueLeaf < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "leaf"
      map_element "name", to: :name
    end
  end

  class ResidueMid < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :leaf, ResidueLeaf

    xml do
      element "mid"
      map_element "label", to: :label
      map_element "leaf", to: :leaf
    end
  end

  class ResidueRoot < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :mid, ResidueMid

    xml do
      element "root"
      map_element "title", to: :title
      map_element "mid", to: :mid
    end
  end

  # A self-referential ordered model: its child row is the cycle point.
  class OrderedNode < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :node, OrderedNode, collection: true

    xml do
      element "node"
      ordered
      map_attribute "name", to: :name
      map_element "node", to: :node
    end
  end

  # A mixed-content child whose plan has only content rows (plus
  # attributes): every child element is unknown to it.
  class ContentOnlyChild < Lutaml::Model::Serializable
    attribute :text, :string, collection: true
    attribute :lang, :string

    xml do
      element "child"
      mixed_content
      map_attribute "lang", to: :lang
      map_content to: :text
    end
  end

  class ContentOnlyParent < Lutaml::Model::Serializable
    attribute :child, ContentOnlyChild

    xml do
      element "parent"
      map_element "child", to: :child
    end
  end

  def self.canonical?(left, right)
    return true if left == right

    SotaLensLaws::XmlOracle.new.equivalent?(left, right)
  rescue StandardError
    false
  end

  # Parse +xml+ with the plan fast path forced to +fast_path+ (restored
  # afterwards), the other lane left as the interpretive walk.
  def self.of_lane(klass, xml, fast_path:)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = fast_path
    klass.from_xml(xml)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  # The complement state both lanes must agree on for the same element.
  def self.complement_signature(complement)
    {
      nested: complement.nested_residue?,
      merge: complement.merge_required?,
      entries: complement.entries.map do |entry|
        [entry.kind, entry.name, entry.modeled, entry.namespace_uri,
         entry.namespace_prefix, entry.attributes, entry.text, entry.raw]
      end,
      namespaces: complement.namespaces.map do |use|
        [use.uri, use.prefix, use.declared_at]
      end,
    }
  end
end

RSpec.describe "first-class Complement" do
  describe "the parse contract" do
    it "yields model + complement through the explicit entry point" do
      model, complement = ComplementSpec::Record.from_xml_with_complement(
        "<record><title>t</title><unknown>u</unknown></record>",
      )

      expect(complement).to be_a(Lutaml::Model::Complement)
      expect(complement).to equal(model.complement)
      expect(complement.format).to eq(:xml)
      expect(complement.ordered_entries.map(&:name)).to eq(%w[title unknown])
      expect(complement.unknown_children.keys).to eq(["unknown"])
      expect(complement.unknown_children["unknown"].first.raw)
        .to include("<unknown>u</unknown>")
    end

    it "gives a clean parse an empty complement with metadata" do
      model = ComplementSpec::Record.from_xml(
        "<record><title>t</title><tag>a</tag></record>",
      )

      expect(model.complement).to be_a(Lutaml::Model::Complement)
      expect(model.complement.empty?).to be(true)
      expect(model.complement.entries.map(&:name)).to eq(%w[title tag])
      expect(model.complement.entries.map(&:modeled)).to all(be(true))
    end

    it "does not capture a map_all element's content as text residue" do
      model = ComplementSpec::MarkedUpText.from_xml(
        "<formattedref>ISO 123:1985</formattedref>",
      )

      expect(model.content).to eq("ISO 123:1985")
      expect(model.to_xml).to eq(
        "<formattedref>ISO 123:1985</formattedref>",
      )
    end

    it "records namespaces seen and prefix spellings" do
      model = ComplementSpec::PrefixedRecord.from_xml(
        '<z:record xmlns:z="urn:complement:prefixed">' \
        "<z:title>t</z:title></z:record>",
      )

      expect(model.complement.namespaces.map { |use| [use.uri, use.prefix] })
        .to include(["urn:complement:prefixed", "z"])
      expect(model.complement.prefix_spellings["urn:complement:prefixed"])
        .to include("z")
    end
  end

  describe "residue survives parse -> edit -> put" do
    it "keeps unknown children, comments, PIs, text and document residue" do
      xml = "<!--outer--><?pi-top data?>" \
            "<record><!--inner--><title>old</title>" \
            "<?pi-in body?><unknown a=\"1\"><kid>z</kid></unknown>" \
            "tail text</record><!--after-->"
      model = ComplementSpec::Record.from_xml(xml)
      model.title = "new"

      output = model.to_xml
      expected = "<!--outer--><?pi-top data?>" \
                 "<record><!--inner--><title>new</title>" \
                 "<?pi-in body?><unknown a=\"1\"><kid>z</kid></unknown>" \
                 "tail text</record><!--after-->"

      expect(ComplementSpec.canonical?(output, expected)).to be(true)
      expect(model.complement.comments.map(&:text)).to eq(["inner"])
      expect(model.complement.processing_instructions.map(&:name))
        .to eq(["pi-in"])
      expect(model.complement.text_residue.map(&:text)).to eq(["tail text"])
      expect(model.complement.document_residue.map(&:location))
        .to eq(%i[before_root before_root after_root])
    end

    it "does not treat a misplaced XML declaration as document PI residue" do
      # A comment before the declaration makes libxml parse the
      # `<?xml ...?>` as a processing instruction named "xml". It is the
      # declaration, not residue: re-emitting it as a PI became a second
      # declaration and raised on to_xml(declaration: true).
      xml = "<!--outer-->\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" \
            "<record><title>old</title></record>"
      model = Lutaml::Model::Config.with_adapter(xml: :nokogiri) do
        ComplementSpec::Record.from_xml(xml)
      end
      output = Lutaml::Model::Config.with_adapter(xml: :nokogiri) do
        model.to_xml(declaration: true)
      end

      expect(output).to start_with("<?xml")
      expect(output).to include("<record>")
      expect(output.scan("<?xml ").length).to eq(1)
      expect(model.complement.document_residue.map(&:kind))
        .to eq([:comment])
    end

    it "keeps a PI inside a nested child element, as it does on the root" do
      root_xml = '<graphic href="a"><?img x.eps?></graphic>'
      expect(ComplementSpec::PiGraphic.from_xml(root_xml).to_xml)
        .to include("<?img x.eps?>")

      xml = '<fig><label>L</label><graphic href="a"><?img x.eps?></graphic>' \
            '<graphic href="b"><?img y.eps?></graphic></fig>'
      output = ComplementSpec::PiFigure.from_xml(xml).to_xml

      expect(ComplementSpec.canonical?(output, xml)).to be(true)
      expect(output.scan(/<\?img [xy]\.eps\?>/))
        .to eq(["<?img x.eps?>", "<?img y.eps?>"])
    end

    it "keeps a PI inside an ordered child, as the root keeps it" do
      root_xml = '<child href="a"><?img x.eps?></child>'
      expect(ComplementSpec::PiOrderedChild.from_xml(root_xml).to_xml)
        .to include("<?img x.eps?>")

      xml = '<parent><label>L</label><child href="a"><?img x.eps?></child>' \
            "</parent>"
      [ComplementSpec::PiOrderedParent,
       ComplementSpec::PiPlainParent].each do |parent|
        output = parent.from_xml(xml).to_xml

        expect(ComplementSpec.canonical?(output, xml))
          .to be(true), "#{parent.name} dropped the PI: #{output}"
        expect(output).to include("<?img x.eps?>")
      end
    end

    it "keeps a PI in an element nested below an ordered child" do
      xml = '<parent><label>L</label><child><note lang="en"><?img x.eps?>' \
            "</note></child></parent>"
      output = ComplementSpec::PiHolderParent.from_xml(xml).to_xml

      expect(ComplementSpec.canonical?(output, xml)).to be(true)
      expect(output).to include("<?img x.eps?>")
    end

    it "keeps an unknown element inside an ordered child and below it" do
      [
        '<parent><label>L</label><child><extra a="1">x</extra></child>' \
        "</parent>",
        '<parent><label>L</label><child><note lang="en"><extra>x</extra>' \
        "</note></child></parent>",
      ].each do |xml|
        [ComplementSpec::PiHolderParent,
         ComplementSpec::PiOrderedHolderParent].each do |parent|
          output = parent.from_xml(xml).to_xml

          expect(ComplementSpec.canonical?(output, xml))
            .to be(true), "#{parent.name} dropped <extra>: #{output}"
        end
      end
    end

    it "keeps an unknown element inside a self-referential ordered child" do
      xml = '<node name="a"><node name="b"><zzz/></node></node>'
      output = ComplementSpec::OrderedNode.from_xml(xml).to_xml

      expect(ComplementSpec.canonical?(output, xml)).to be(true)
      expect(output).to include("<zzz/>")
    end

    it "keeps an unknown element inside a content-only mixed child" do
      [
        '<parent><child lang="x">hi<extra/></child></parent>',
        '<parent><child lang="x"><extra>e</extra></child></parent>',
        "<parent><child>a<b>bold</b>c</child></parent>",
      ].each do |xml|
        output = ComplementSpec::ContentOnlyParent.from_xml(xml).to_xml

        expect(ComplementSpec.canonical?(output, xml))
          .to be(true), "dropped the unknown element: #{output}"
      end
    end

    it "re-entangles ordered residue around a programmatic append" do
      xml = "<!--top--><container><!--c1--><alpha>A</alpha>" \
            "<unknown>u</unknown><item>i1</item>" \
            "<omega>O</omega><!--c2--></container>"
      model = ComplementSpec::OrderedRecord.from_xml(xml)
      model.items << "i2"
      model.alpha = "AA"

      output = model.to_xml
      expect(output).to include("<!--top-->", "<!--c1-->", "<!--c2-->")
      expect(output).to include("<unknown>u</unknown>")
      expect(output).to include("<alpha>AA</alpha>")
      expect(output).to include("<item>i1</item>", "<item>i2</item>")
      expect(output.index("<item>i1</item>")).to be <
        output.index("<item>i2</item>")

      reparsed = ComplementSpec::OrderedRecord.from_xml(output)
      expect(reparsed.items).to eq(%w[i1 i2])
      expect(ComplementSpec.canonical?(reparsed.to_xml, output)).to be(true)
    end

    it "keeps a programmatic collection append alongside plain residue" do
      xml = "<record><title>T</title><unknown>u</unknown>" \
            "<tag>a</tag></record>"
      model = ComplementSpec::Record.from_xml(xml)
      model.tags << "b"

      output = model.to_xml
      expect(output).to include("<title>T</title>")
      expect(output).to include("<unknown>u</unknown>")
      expect(output).to include("<tag>a</tag>", "<tag>b</tag>")
    end

    it "keeps prefix spellings and programmatic namespace additions" do
      xml = '<z:record xmlns:z="urn:complement:prefixed">' \
            "<z:title>old</z:title></z:record>"
      model = ComplementSpec::PrefixedRecord.from_xml(xml)
      model.title = "new"
      model.complement.add_namespace("urn:complement:added", prefix: "nn")

      output = model.to_xml
      expect(output).to include('xmlns:z="urn:complement:prefixed"')
      expect(output).to include('xmlns:nn="urn:complement:added"')
      expect(output).to include("<z:title>new</z:title>")

      reparsed = ComplementSpec::PrefixedRecord.from_xml(output)
      expect(reparsed.complement.prefix_spellings)
        .to include("urn:complement:added" => ["nn"])
      reparsed.title = "again"
      expect(reparsed.to_xml).to include('xmlns:nn="urn:complement:added"')
    end
  end

  describe "a container mixing several collection attributes" do
    # Reduced from newsmlg2's LISTING_24 (lutaml/lutaml#1941): the
    # dot-run text inside a newsItem and the itemRef children inside a
    # packageItem are residue of those members; the itemSet's own
    # children are modelled either way.
    let(:source) do
      "<newsMessage><itemSet>" \
        "<packageItem guid=\"P\"><itemRef residref=\"N1\"/></packageItem>" \
        "<newsItem guid=\"N1\"> ..... </newsItem>" \
        "<newsItem guid=\"N2\"/>" \
        "</itemSet></newsMessage>"
    end
    let(:model) { ComplementSpec::ListingMessage.from_xml(source) }

    it "records the members as modelled and the residue on the members" do
      item_set = model.item_set

      expect(item_set.complement.residue_entries).to be_empty
      expect(item_set.complement.entries.map(&:name))
        .to eq(%w[packageItem newsItem newsItem])
      expect(item_set.news_items.first.complement.text_residue.map(&:text))
        .to eq([" ..... "])
      expect(item_set.package_items.first.complement.unknown_children.keys)
        .to eq(["itemRef"])
    end

    it "puts each member once, carrying the residue of each" do
      output = model.to_xml

      expect(output.scan("<newsItem ").length).to eq(2)
      expect(output.scan("<packageItem ").length).to eq(1)
      expect(output.scan("<itemRef ").length).to eq(1)
      expect(output).to include(" ..... ")

      reparsed = ComplementSpec::ListingMessage.from_xml(output)
      expect(reparsed.to_xml).to eq(output)
    end

    it "flags nested residue on the ancestors and never on the members" do
      item_set = model.item_set

      expect(item_set.complement.nested_residue?).to be(true)
      expect(item_set.complement.empty?).to be(false)
      expect(model.complement.nested_residue?).to be(true)
      expect(model.complement.merge_required?).to be(true)

      # A member's own residue is direct residue, and a member without
      # any carries no flag at all.
      expect(item_set.news_items.first.complement.nested_residue?).to be(false)
      expect(item_set.news_items.last.complement.nested_residue?).to be(false)
      expect(item_set.news_items.last.complement.empty?).to be(true)
    end
  end

  describe "put as a merge" do
    it "merges an explicit complement supplied on put" do
      model = ComplementSpec::Record.new(title: "t")
      extra = Lutaml::Model::Complement.new(format: :xml)
      extra.add_entry(
        Lutaml::Model::Complement::Entry.new(
          kind: :comment, text: "explicit", modeled: false,
        ),
      )

      output = ComplementSpec::Record.to_xml_with_complement(model, extra)
      expect(output).to include("<!--explicit-->")
      expect(output).to include("<title>t</title>")
    end

    it "does not duplicate residue when the parsed complement is passed back explicitly" do
      model, complement = ComplementSpec::Record.from_xml_with_complement(
        "<record><title>t</title><unknown>u</unknown></record>",
      )

      output = ComplementSpec::Record.to_xml_with_complement(model, complement)
      expect(output.scan("<unknown>").length).to eq(1)
    end

    it "merges two complements without mutating either" do
      left = Lutaml::Model::Complement.new(format: :xml)
      left.add_namespace("urn:left", prefix: "l")
      right = Lutaml::Model::Complement.new(format: :xml)
      right.add_namespace("urn:right", prefix: "r")

      merged = left.merge(right)
      expect(merged.namespace_additions.map(&:uri))
        .to eq(%w[urn:left urn:right])
      expect(left.namespace_additions.map(&:uri)).to eq(["urn:left"])
      expect(right.namespace_additions.map(&:uri)).to eq(["urn:right"])
    end

    it "keeps KV unknown fields through parse -> edit -> put" do
      model = ComplementSpec::KvDoc.from_json('{"name":"old","extra":1}')
      expect(model.complement.unknown_fields).to eq("extra" => 1)

      model.name = "new"
      expect(model.to_json).to eq('{"name":"new","extra":1}')

      reparsed = ComplementSpec::KvDoc.from_json(model.to_json)
      expect(reparsed.complement.unknown_fields).to eq("extra" => 1)
    end

    it "yields an empty complement from the KV with-complement entry point" do
      model, complement = ComplementSpec::KvDoc.from_json_with_complement(
        '{"name":"n"}',
      )

      expect(model.name).to eq("n")
      expect(complement).to be_a(Lutaml::Model::Complement)
      expect(complement.format).to eq(:json)
      expect(complement.empty?).to be(true)
    end
  end

  describe "compiled lane integration" do
    around do |example|
      previous = ENV.fetch("PLAN_COMPILE_STATS", nil)
      previous_fast_path = Lutaml::Model::Config.instance.xml_plan_fast_path
      ENV["PLAN_COMPILE_STATS"] = "1"
      Lutaml::Model::Config.instance.xml_plan_fast_path = true
      Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
      example.run
    ensure
      Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
      Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast_path
      ENV["PLAN_COMPILE_STATS"] = previous
    end

    before do
      # The examples below observe the compiled lane: pin it when the
      # surrounding suite runs with the fast path off.
      Lutaml::Model::Config.instance.xml_plan_fast_path = true
      require "leptris/xml"
      # The gem can install without a native library for this platform
      # (arm64-darwin in leptris 1.10.8.4); moxml's default then falls back
      # to Nokogiri and the compiled lane these examples observe never runs.
      skip "leptris not available" unless Lutaml::Xml.moxml_engine == :leptris
    rescue LoadError
      skip "leptris not available"
    end

    it "names the complement capability clauses on the histogram" do
      model = ComplementSpec::Record.from_xml(
        "<!--c--><record><title>t</title><unknown>u</unknown></record>",
      )
      model.title = "edited"
      model.to_xml

      stats = Lutaml::Xml::Leptris::PlanCompiler.plan_stats
      expect(stats.keys).to include(
        :complement_unknown_children,
        :complement_document_residue,
      )
    end

    it "records the parse fallback clause for unthreadable nested residue" do
      ComplementSpec::NestedHolder.from_xml(
        "<holder><child><name>n</name><nested-unknown>x</nested-unknown>" \
        "</child></holder>",
      )

      expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats)
        .to include(:complement_unknown_children)
    end

    it "keeps an unknown element in an ordered child on the plan lane" do
      holder = ComplementSpec::PiHolderParent.from_xml(
        "<parent><label>L</label><child><extra>x</extra></child></parent>",
      )
      node = ComplementSpec::OrderedNode.from_xml(
        '<node name="a"><node name="b"><zzz/></node></node>',
      )

      expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats)
        .not_to include(:complement_unknown_children)
      expect(holder.child.complement.unknown_children.keys).to eq(["extra"])
      expect(node.node.first.complement.unknown_children.keys).to eq(["zzz"])
      expect(node.complement.nested_residue?).to be(true)
    end

    it "keeps an element in a content-only mixed child on the plan lane" do
      model = ComplementSpec::ContentOnlyParent.from_xml(
        '<parent><child lang="x">hi<extra/></child></parent>',
      )

      expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats)
        .not_to include(:complement_unknown_children)
      expect(model.child.complement.unknown_children.keys).to eq(["extra"])
      expect(model.complement.nested_residue?).to be(true)
    end

    it "captures the same ordered-child residue as the interpretive lane" do
      xml = '<parent><label>L</label><child><note lang="en"/>' \
            '<extra a="1">x</extra></child></parent>'
      [ComplementSpec::PiHolderParent,
       ComplementSpec::PiOrderedHolderParent].each do |klass|
        plan = ComplementSpec.of_lane(klass, xml, fast_path: true)
        walk = ComplementSpec.of_lane(klass, xml, fast_path: false)

        expect(ComplementSpec.complement_signature(plan.child.complement))
          .to eq(ComplementSpec.complement_signature(walk.child.complement))
        expect(ComplementSpec.complement_signature(plan.complement))
          .to eq(ComplementSpec.complement_signature(walk.complement))
        expect(plan.to_xml).to eq(walk.to_xml)
      end
    end

    it "captures the same content-only mixed child residue as the interpretive lane" do
      xml = '<parent><child lang="x">hi<extra/></child></parent>'
      plan = ComplementSpec.of_lane(ComplementSpec::ContentOnlyParent, xml,
                                    fast_path: true)
      walk = ComplementSpec.of_lane(ComplementSpec::ContentOnlyParent, xml,
                                    fast_path: false)

      expect(ComplementSpec.complement_signature(plan.child.complement))
        .to eq(ComplementSpec.complement_signature(walk.child.complement))
      expect(ComplementSpec.complement_signature(plan.complement))
        .to eq(ComplementSpec.complement_signature(walk.complement))
      expect(plan.to_xml).to eq(walk.to_xml)
    end

    it "keeps a clean content-only mixed child on the plan lane" do
      ComplementSpec::ContentOnlyParent.from_xml(
        '<parent><child lang="x">hi</child></parent>',
      )

      expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
        .not_to include(:complement_unknown_children)
    end

    it "keeps a clean ordered child on the plan lane" do
      ComplementSpec::PiHolderParent.from_xml(
        '<parent><label>L</label><child><note lang="en"/></child></parent>',
      )
      ComplementSpec::OrderedNode.from_xml(
        '<node name="a"><node name="b"/></node>',
      )

      expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
        .not_to include(:complement_unknown_children)
    end
  end

  describe "nested comment and PI residue on the compiled lane" do
    let(:fast_path) { true }
    let(:nested_xml) do
      "<root><!--r--><title>t</title>" \
        "<mid><!--m--><label>L</label>" \
        "<leaf><!--l--><?img x.eps?><name>n</name></leaf></mid></root>"
    end

    around do |example|
      previous_stats = ENV.fetch("PLAN_COMPILE_STATS", nil)
      previous_fast = Lutaml::Model::Config.instance.xml_plan_fast_path
      ENV["PLAN_COMPILE_STATS"] = "1"
      Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
      Lutaml::Model::Config.instance.xml_plan_fast_path = fast_path
      example.run
    ensure
      Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast
      Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
      ENV["PLAN_COMPILE_STATS"] = previous_stats
    end

    before do
      require "leptris/xml"
      skip "leptris not available" unless Lutaml::Xml.moxml_engine == :leptris
    rescue LoadError
      skip "leptris not available"
    end

    def parse_at_fast_path(klass, xml, enabled)
      previous = Lutaml::Model::Config.instance.xml_plan_fast_path
      Lutaml::Model::Config.instance.xml_plan_fast_path = enabled
      klass.from_xml(xml)
    ensure
      Lutaml::Model::Config.instance.xml_plan_fast_path = previous
    end

    def nested_state(model)
      [model, model.mid, model.mid.leaf].map { |m| m.complement.to_h }
    end

    [true, false].each do |enabled|
      context "with the plan fast path #{enabled ? 'on' : 'off'}" do
        let(:fast_path) { enabled }

        it "threads nested comments and PIs into the owning complements" do
          model = ComplementSpec::ResidueRoot.from_xml(nested_xml)

          expect(model.complement.nested_residue?).to be(true)
          expect(model.complement.comments.map(&:text)).to eq(["r"])
          expect(model.complement.entries.map { |e| [e.kind, e.name] })
            .to eq([[:comment, nil], [:element, "title"],
                    [:element, "mid"]])

          expect(model.mid.complement.nested_residue?).to be(true)
          expect(model.mid.complement.comments.map(&:text)).to eq(["m"])
          expect(model.mid.complement.entries.map { |e| [e.kind, e.name] })
            .to eq([[:comment, nil], [:element, "label"],
                    [:element, "leaf"]])

          leaf = model.mid.leaf.complement
          expect(leaf.nested_residue?).to be(false)
          expect(leaf.comments.map(&:text)).to eq(["l"])
          expect(leaf.processing_instructions.map(&:name)).to eq(["img"])
          expect(leaf.processing_instructions.map(&:text)).to eq(["x.eps"])
          expect(leaf.entries.map { |e| [e.kind, e.name] }).to eq(
            [[:comment, nil], [:processing_instruction, "img"],
             [:element, "name"]],
          )
        end

        it "matches the other lane's complement state and output" do
          model = ComplementSpec::ResidueRoot.from_xml(nested_xml)
          other = parse_at_fast_path(
            ComplementSpec::ResidueRoot, nested_xml, !fast_path
          )

          expect(nested_state(model)).to eq(nested_state(other))
          expect(model.to_xml).to eq(other.to_xml)
        end

        it "records no comment or PI fallback clause on the plan lane" do
          ComplementSpec::ResidueRoot.from_xml(nested_xml)

          expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
            .not_to include(:complement_comments,
                            :complement_processing_instructions)
        end

        it "keeps a PI inside an ordered child on the plan lane" do
          xml = "<parent><label>L</label>" \
                '<child href="a"><?img x.eps?></child></parent>'
          model = ComplementSpec::PiOrderedParent.from_xml(xml)
          other = parse_at_fast_path(
            ComplementSpec::PiOrderedParent, xml, !fast_path
          )

          expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
            .not_to include(:complement_processing_instructions)
          expect(model.complement.nested_residue?).to be(true)
          expect(model.child.complement.nested_residue?).to be(false)
          expect(model.child.complement.processing_instructions.map(&:name))
            .to eq(["img"])
          expect(model.complement.to_h).to eq(other.complement.to_h)
          expect(model.child.complement.to_h)
            .to eq(other.child.complement.to_h)
          expect(model.to_xml).to eq(other.to_xml)
        end

        it "keeps a PI in an element nested below an ordered child" do
          xml = "<parent><label>L</label><child>" \
                '<note lang="en"><?img x.eps?></note></child></parent>'
          [ComplementSpec::PiHolderParent,
           ComplementSpec::PiOrderedHolderParent].each do |klass|
            model = klass.from_xml(xml)
            other = parse_at_fast_path(klass, xml, !fast_path)

            expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
              .not_to include(:complement_processing_instructions)
            expect(model.child.complement.nested_residue?).to be(true)
            expect(model.child.complement.entries.map(&:name))
              .to eq(["note"])
            expect(model.child.note.complement.processing_instructions
              .map(&:name)).to eq(["img"])
            expect(model.child.note.complement.nested_residue?).to be(false)
            expect(model.complement.to_h).to eq(other.complement.to_h)
            expect(model.child.complement.to_h)
              .to eq(other.child.complement.to_h)
            expect(model.child.note.complement.to_h)
              .to eq(other.child.note.complement.to_h)
            expect(model.to_xml).to eq(other.to_xml)
          end
        end
      end
    end

    it "walks the document on the plan lane through PlanWalk" do
      walked = Lutaml::Xml::Leptris::PlanWalk.call(
        ComplementSpec::ResidueRoot, nested_xml
      )

      expect(walked).to be_a(ComplementSpec::ResidueRoot)
      expect(walked.mid.leaf.complement.comments.map(&:text)).to eq(["l"])
      expect(walked.mid.leaf.complement.processing_instructions.map(&:name))
        .to eq(["img"])
    end

    it "scans nested residue into per-node complements with no clause" do
      plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
        ComplementSpec::ResidueRoot, :default
      )
      document = Leptris::XML.parse(nested_xml)

      report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

      expect(report.clauses).to be_empty
      expect(report.child_complements.size).to eq(2)
      expect(report.child_complements.values.flat_map(&:comments).map(&:text))
        .to contain_exactly("m", "l")
      expect(report.child_complements.values.count(&:nested_residue?))
        .to eq(1)
    end
  end

  describe "corpora round-trip" do
    it "round-trips the OSCAL basic catalog through parse -> edit -> put" do
      source = File.read(fixture_path("complement/oscal-basic-catalog.xml"))
      catalog = ComplementSpec::OscalCatalog.from_xml(source)
      expect(catalog.uuid).to eq("74c8ba1e-5cd4-4ad1-bbfd-d888e2f6c724")

      catalog.uuid = "00000000-0000-4000-8000-000000000000"
      output = catalog.to_xml
      expected = source.sub(
        "74c8ba1e-5cd4-4ad1-bbfd-d888e2f6c724", catalog.uuid
      )

      expect(ComplementSpec.canonical?(output, expected)).to be(true)
      expect(catalog.complement.unknown_children.keys)
        .to include("metadata", "group")
    end

    it "round-trips the uniword shared-schemas extract through parse -> edit -> put" do
      source = File.read(
        fixture_path("complement/uniword-shared-schemas.xml"),
      )
      properties = ComplementSpec::CustomProperties.from_xml(source)
      expect(properties.properties.map(&:name))
        .to eq(%w[AssetID ContentTypeId])
      expect(properties.properties.first.lpwstr.value).to eq("TF10002067")

      properties.properties.first.name = "AssetID-edited"
      output = properties.to_xml
      expected = source.sub('name="AssetID"', 'name="AssetID-edited"')

      expect(ComplementSpec.canonical?(output, expected)).to be(true)
      expect(properties.complement.unknown_children.keys)
        .to eq(["vendor:extension"])
      expect(
        properties.complement.prefix_spellings[
          "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes",
        ],
      ).to include("vt")
    end
  end

  describe "capture plan" do
    it "memoizes the rule classification of a finalized mapping" do
      mapping = ComplementSpec::Record.mappings_for(:xml)
      first = Lutaml::Xml::ComplementSupport.capture_plan(mapping, nil)
      second = Lutaml::Xml::ComplementSupport.capture_plan(mapping, nil)

      expect(second).to equal(first)
      content_rule, element_rules, pi_targets, modeled_names = first
      expect(content_rule).to be_nil
      expect(element_rules.map(&:name)).to eq(%w[title tag])
      expect(pi_targets).to eq([])
      expect(modeled_names.keys).to include("title", "tag")
      expect(second).to be_frozen
    end

    it "uses an empty plan when the model has no mapping" do
      plan = Lutaml::Xml::ComplementSupport.capture_plan(nil, nil)
      expect(plan).to equal(Lutaml::Xml::ComplementSupport::EMPTY_CAPTURE_PLAN)
    end
  end
end
