# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# Option parity for the XML plan serializer: the plan lane accepts the
# options the root to_xml call uses (declaration, encoding,
# escape_entities, indent) and produces byte-identical output to the
# interpretive writer for every supported combination.
module PlanSerializerOptionsSpec
  class Doc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :text, :string
    attribute :kids, :string, collection: true

    xml do
      element "doc"
      map_attribute "name", to: :name
      map_element "text", to: :text
      map_element "kid", to: :kids
    end
  end

  class CdataDoc < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "cdoc"
      map_element "text", to: :text, cdata: true
    end
  end

  class Ns < Lutaml::Xml::Namespace
    uri "http://example.com/options"
    prefix_default "o"
  end

  class NamespacedDoc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :text, :string
    attribute :kids, :string, collection: true

    xml do
      element "doc"
      namespace Ns
      map_attribute "name", to: :name
      map_element "text", to: :text
      map_element "kid", to: :kids
    end
  end

  class MixedDoc < Lutaml::Model::Serializable
    attribute :runs, :string, collection: true
    attribute :bold, :string, collection: true

    xml do
      element "mixed"
      mixed_content
      map_content to: :runs
      map_element "b", to: :bold
    end
  end

  class OrderedDoc < Lutaml::Model::Serializable
    attribute :alpha, :string
    attribute :beta, :string
    attribute :items, :string, collection: true

    xml do
      element "container"
      ordered
      map_element "alpha", to: :alpha
      map_element "beta", to: :beta
      map_element "item", to: :items
    end
  end
end

RSpec.describe "XML plan serializer options" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def lanes(instance, options = {})
    result = {}
    [true, false].each do |fast|
      Lutaml::Model::Config.instance.xml_plan_fast_path = fast
      result[fast] = instance.to_xml(options.dup)
    end
    result
  end

  def expect_parity(instance, options = {})
    result = lanes(instance, options)
    expect(result[true]).to eq(result[false])
    result[true]
  end

  let(:doc) do
    PlanSerializerOptionsSpec::Doc.new(
      name: "n1",
      text: "x & y < z &nbsp; q &amp; &#160;",
      kids: ["a & b", "&copy;"],
    )
  end

  it "keeps the default output shape unchanged" do
    out = expect_parity(doc)

    expect(out).to eq(
      %(<doc name="n1">\n  <text>x &amp; y &lt; z &nbsp; q &amp;amp; &amp;#160;</text>\n  <kid>a &amp; b</kid>\n  <kid>&copy;</kid>\n</doc>),
    )
  end

  it "matches the interpretive serializer for declaration options" do
    outputs = [
      { declaration: true },
      { declaration: false },
      { declaration: "1.1" },
      { declaration: :preserve },
      { declaration: true, standalone: true },
      { declaration: true, standalone: false },
      { declaration: true, standalone: :preserve },
    ].map do |options|
      expect_parity(doc, options)
    end

    expect(outputs).to all(be_a(String))
  end

  it "matches the interpretive serializer for encoding options" do
    out = expect_parity(doc, { encoding: "UTF-8" })
    expect(out).to start_with(
      %(<?xml version="1.0" encoding="UTF-8"?>\n<doc name="n1">),
    )

    expect_parity(doc, { encoding: nil })
    expect_parity(doc, { declaration: true, encoding: "UTF-8" })
    expect_parity(doc, { declaration: true, encoding: nil })
    expect_parity(doc, { declaration: false, encoding: "UTF-8" })
    expect_parity(doc, { declaration: "1.1", encoding: "UTF-8" })

    latin = lanes(doc, { declaration: true, encoding: "ISO-8859-1" })
    expect(latin[true]).to eq(latin[false])
    expect(latin[true].encoding).to eq(Encoding::ISO_8859_1)
    expect(latin[true]).to include(%(encoding="ISO-8859-1"))
  end

  it "matches the interpretive serializer for escape_entities" do
    escaped = expect_parity(doc, { escape_entities: true })
    expect(escaped).to include("x &amp; y &lt; z &amp;nbsp; q &amp;amp; &amp;#160;")
    expect(escaped).to include("<kid>a &amp; b</kid>")

    literal = expect_parity(doc, { escape_entities: false })
    expect(literal).to include("x &amp; y &lt; z &nbsp; q &amp;amp; &amp;#160;")

    expect_parity(doc, { declaration: true, escape_entities: true })
  end

  it "matches the interpretive serializer for indent options" do
    compact = expect_parity(doc, { indent: 0 })
    expect(compact).to eq(
      %(<doc name="n1"><text>x &amp; y &lt; z &nbsp; q &amp;amp; &amp;#160;</text><kid>a &amp; b</kid><kid>&copy;</kid></doc>),
    )

    expect_parity(doc, { indent: 4 })
    expect_parity(doc, { indent: 0, pretty: true })
    expect_parity(doc, { declaration: true, indent: 0 })
    expect_parity(doc, { declaration: true, encoding: "UTF-8", indent: 0 })
  end

  it "matches the interpretive serializer for the PDFA option combination" do
    options = {
      declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0
    }
    out = expect_parity(doc, options)

    expect(out).to eq(
      %(<?xml version="1.0" encoding="UTF-8"?>\n<doc name="n1"><text>x &amp; y &lt; z &amp;nbsp; q &amp;amp; &amp;#160;</text><kid>a &amp; b</kid><kid>&amp;copy;</kid></doc>\n),
    )
  end

  it "matches the interpretive serializer for line endings" do
    out = expect_parity(doc, { declaration: true, line_ending: "\r\n" })
    expect(out).to include("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\r\n")
    expect(out).to include("</doc>\r\n")

    expect_parity(doc, { line_ending: "\r\n" })
  end

  it "matches the interpretive serializer for CDATA content" do
    instance = PlanSerializerOptionsSpec::CdataDoc.new(text: "x & y < z &nbsp; ]]> q")

    expect(expect_parity(instance)).to be_a(String)
    expect_parity(instance, { escape_entities: true })
    expect_parity(
      instance,
      { declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0 },
    )
  end

  it "matches the interpretive serializer for a namespaced model (DOM lane)" do
    instance = PlanSerializerOptionsSpec::NamespacedDoc.new(
      name: "n1", text: "a & b &nbsp;", kids: ["x &amp;"],
    )

    expect(expect_parity(instance)).to include(
      %(xmlns="http://example.com/options"),
    )
    expect_parity(instance, { declaration: true, indent: 0 })
    expect_parity(
      instance,
      { declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0 },
    )
  end

  it "matches the interpretive serializer for an ordered mixed model" do
    instance = PlanSerializerOptionsSpec::MixedDoc.from_xml(
      "<mixed>hi &amp; &nbsp; <b>bold &copy;</b> tail</mixed>",
    )

    expect(expect_parity(instance)).to include("<b>")
    expect_parity(instance, { declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0 })
    expect_parity(instance, { escape_entities: true })
  end

  it "matches the interpretive serializer for a parsed model" do
    parsed = PlanSerializerOptionsSpec::Doc.from_xml(
      %(<doc name="n1"><text>a &nbsp; b</text></doc>),
    )

    expect(expect_parity(parsed)).to include("<text>")
    expect_parity(parsed, { declaration: true, encoding: "UTF-8" })
    expect_parity(parsed, { escape_entities: true })
  end

  it "omits parsed empty ordered scalars like the interpretive serializer" do
    parsed = PlanSerializerOptionsSpec::OrderedDoc.from_xml(
      "<container><alpha>fifty</alpha><beta></beta></container>",
    )

    expect(parsed.beta).to eq("")
    expect(expect_parity(parsed, { indent: 0 })).to eq(
      "<container><alpha>fifty</alpha></container>",
    )
    expect(expect_parity(parsed)).not_to include("<beta")
  end
end
