# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# The PDFA/Standoc root shape on the plan lane: an ordered, namespaced
# root built programmatically (no element_order), carrying a duplicated
# inherited mapping rule, namespace-less child models, deferred children
# (plan-less subtrees) and nested namespace islands. The plan serializer
# must ride the lane and match the interpretive writer byte for byte.
module ConstructedRootPlanSpec
  class RootNs < Lutaml::Xml::Namespace
    uri "https://example.org/standoc"
    prefix_default "s"
    element_form_default :qualified
  end

  class UnqualifiedNs < Lutaml::Xml::Namespace
    uri "https://example.org/unqualified"
    element_form_default :unqualified
  end

  class PlainNs < Lutaml::Xml::Namespace
    uri "https://example.org/plain"
  end

  class MmlNs < Lutaml::Xml::Namespace
    uri "http://www.w3.org/1998/Math/MathML"
    prefix_default "mml"
  end

  class Island < Lutaml::Model::Serializable
    attribute :v, :string

    xml do
      element "island"
      namespace MmlNs
      map_element "v", to: :v
    end
  end

  class Leaf < Lutaml::Model::Serializable
    attribute :v, :string
    attribute :island, Island

    xml do
      element "leaf"
      map_element "v", to: :v
      map_element "island", to: :island
    end
  end

  class DeferredLeaf < Lutaml::Model::Serializable
    attribute :lookup, Lutaml::Model::Type::Hash
    attribute :note, :string

    xml do
      element "dleaf"
      map_attribute "note", to: :note
      map_element "lookup", to: :lookup
    end
  end

  class Bib < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "bibdata"
      map_element "title", to: :title
    end
  end

  class BaseRoot < Lutaml::Model::Serializable
    attribute :bibdata, Bib
    attribute :name, :string

    xml do
      element "root"
      map_attribute "name", to: :name
      map_element "bibdata", to: :bibdata
    end
  end

  # The metanorma Standoc root shape: the subclass mapping redeclares
  # bibdata under its own namespace mapping, so both inherited and own
  # rules stay in the mapping (the plan keeps both rows for hydration).
  class OrderedRoot < BaseRoot
    attribute :leaf, Leaf
    attribute :deferred, DeferredLeaf
    attribute :sections, :string, collection: true

    xml do
      element "root"
      ordered
      namespace RootNs
      map_element "bibdata", to: :bibdata
      map_element "leaf", to: :leaf
      map_element "dleaf", to: :deferred
      map_element "section", to: :sections
    end
  end

  class UnqualifiedRoot < Lutaml::Model::Serializable
    attribute :deferred, DeferredLeaf

    xml do
      element "root"
      namespace UnqualifiedNs
      map_element "dleaf", to: :deferred
    end
  end

  class PlainRoot < Lutaml::Model::Serializable
    attribute :deferred, DeferredLeaf

    xml do
      element "root"
      namespace PlainNs
      map_element "dleaf", to: :deferred
    end
  end

  class QualifiedFormRoot < Lutaml::Model::Serializable
    attribute :u, :string
    attribute :v, :string

    xml do
      element "root"
      namespace RootNs
      map_element "u", to: :u, form: :unqualified
      map_element "v", to: :v
    end
  end

  class EmptyLink < Lutaml::Model::Serializable
    attribute :target, :string
    attribute :content, :string, collection: true

    xml do
      element "link"
      mixed_content
      map_attribute "target", to: :target
      map_content to: :content
    end
  end

  class ScalarTol < Lutaml::Model::Serializable
    attribute :item, :string

    xml do
      element "r"
      map_element "a", to: :item
      map_element "b", to: :item
    end
  end

  class OrderedScalarTol < Lutaml::Model::Serializable
    attribute :item, :string

    xml do
      element "r"
      ordered
      map_element "a", to: :item
      map_element "b", to: :item
    end
  end
end

RSpec.describe "constructed root shape on the XML plan lane" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def interpretive(instance, options = {})
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    instance.to_xml(options.dup)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def squashed(xml)
    xml.gsub(/\s+/, " ").strip
  end

  def plan_call(instance, options = {})
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(instance.class, :default)
    Lutaml::Xml::Leptris::PlanSerializer.call(
      instance, plan, nil, pretty: false, options: options.dup
    )
  end

  let(:pdfa_options) do
    { declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0 }
  end
  let(:bib) { ConstructedRootPlanSpec::Bib.new(title: "BD") }

  it "serializes a built ordered root without element_order through the plan lane" do
    instance = ConstructedRootPlanSpec::OrderedRoot.new(
      name: "n",
      bibdata: bib,
      leaf: ConstructedRootPlanSpec::Leaf.new(v: "a"),
      deferred: ConstructedRootPlanSpec::DeferredLeaf.new(
        note: "n", lookup: { "k" => "v" },
      ),
      sections: %w[s1 s2],
    )
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      ConstructedRootPlanSpec::OrderedRoot, :default
    )

    expect(instance.element_order).to be_nil
    expect(plan[:rows].map { |row| [row[0].name, row[2]] }).to eq(
      [["bibdata", :nested], ["bibdata", :nested], ["leaf", :nested],
       ["dleaf", :child_deferred], ["section", :collection_native]],
    )
    out = plan_call(instance, pdfa_options)
    expect(out).to be_a(String)
    expect(out).to eq(interpretive(instance, pdfa_options))
    expect(instance.to_xml(pdfa_options.dup)).to eq(out)
    expect(out.scan("<bibdata>").length).to eq(1)
    expect(out).not_to include("xmlns=\"\"")
  end

  it "keeps a namespace-less child model in the qualified parent's namespace" do
    instance = ConstructedRootPlanSpec::OrderedRoot.new(
      name: "n", bibdata: bib,
      leaf: ConstructedRootPlanSpec::Leaf.new(v: "a")
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(squashed(out)).to include("<leaf> <v>a</v> </leaf>")
    expect(out).not_to include("xmlns=\"\"")
  end

  it "does not treat an unused nested namespace island in the plan tree as unspellable" do
    instance = ConstructedRootPlanSpec::OrderedRoot.new(
      name: "n", bibdata: bib,
      leaf: ConstructedRootPlanSpec::Leaf.new(v: "a")
    )

    expect(plan_call(instance)).to eq(interpretive(instance))
  end

  it "declares a present namespace island on the element and propagates the parent's form" do
    instance = ConstructedRootPlanSpec::OrderedRoot.new(
      name: "n", bibdata: bib,
      leaf: ConstructedRootPlanSpec::Leaf.new(
        v: "a",
        island: ConstructedRootPlanSpec::Island.new(v: "m"),
      )
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(squashed(out)).to include(
      '<island xmlns="http://www.w3.org/1998/Math/MathML"> <v>m</v> </island>',
    )
    expect(out).not_to include("<v xmlns=\"\">m</v>")
  end

  it "keeps a deferred child out of the qualified parent's namespace without opting out" do
    instance = ConstructedRootPlanSpec::OrderedRoot.new(
      name: "n", bibdata: bib,
      deferred: ConstructedRootPlanSpec::DeferredLeaf.new(
        note: "n", lookup: { "k" => "v" },
      )
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(squashed(out)).to include(
      '<dleaf note="n"> <lookup> <k>v</k> </lookup> </dleaf>',
    )
  end

  it "keeps deferred children inherited under an element_form_default :unqualified parent" do
    instance = ConstructedRootPlanSpec::UnqualifiedRoot.new(
      deferred: ConstructedRootPlanSpec::DeferredLeaf.new(
        note: "n", lookup: { "k" => "v" },
      ),
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(squashed(out)).to include(
      '<dleaf note="n"> <lookup> <k>v</k> </lookup> </dleaf>',
    )
  end

  it "opts a deferred child out of an in-scope default namespace when no form is set" do
    instance = ConstructedRootPlanSpec::PlainRoot.new(
      deferred: ConstructedRootPlanSpec::DeferredLeaf.new(
        note: "n", lookup: { "k" => "v" },
      ),
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(out).to include('<dleaf xmlns="" note="n">')
  end

  it "keeps an explicit form :unqualified row opted out under a qualified parent" do
    instance = ConstructedRootPlanSpec::QualifiedFormRoot.new(u: "4", v: "5")

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(out).to include('<u xmlns="">4</u>')
    expect(out).to include("<v>5</v>")
  end

  it "keeps an empty mixed-content element an open/close pair when parsed" do
    instance = ConstructedRootPlanSpec::EmptyLink.from_xml(
      '<link target="x"/>',
    )

    out = plan_call(instance)

    expect(out).to eq(interpretive(instance))
    expect(out).to eq('<link target="x"></link>')
  end

  it "serializes scalar spelling-tolerance rules once under the first spelling" do
    instance = ConstructedRootPlanSpec::ScalarTol.new(item: "x")

    expect(plan_call(instance)).to eq(interpretive(instance))
    expect(instance.to_xml).to eq("<r>\n  <a>x</a>\n</r>")
  end

  it "serializes ordered scalar spelling-tolerance rules once for built and parsed instances" do
    built = ConstructedRootPlanSpec::OrderedScalarTol.new(item: "x")
    expect(plan_call(built)).to eq(interpretive(built))
    expect(built.to_xml).to eq("<r>\n  <a>x</a>\n</r>")

    parsed = ConstructedRootPlanSpec::OrderedScalarTol.from_xml(
      "<r><a>1</a><b>2</b></r>",
    )
    expect(plan_call(parsed)).to eq(interpretive(parsed))
    expect(parsed.to_xml).to eq("<r>\n  <a>2</a>\n</r>")
  end
end
