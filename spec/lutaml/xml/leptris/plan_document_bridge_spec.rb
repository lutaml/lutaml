# frozen_string_literal: true

require "spec_helper"
require "lutaml/xml/leptris"

# The in-memory bridge between the model and a live Leptris DOM:
# PlanSerializer.call_document emits the document without serializing it to
# XML text, and PlanWalk.from_document hydrates a model from an existing
# document. The DOM must be namespace-aware for the presentation passes
# that mutate and duplicate it.
module PlanDocumentBridgeSpec
  MATH_URI = "http://www.w3.org/1998/Math/MathML"
  STANDOC_URI = "https://www.metanorma.org/ns/standoc"

  class StandocNs < Lutaml::Xml::Namespace
    uri STANDOC_URI
    element_form_default :qualified
  end

  class MmlNs < Lutaml::Xml::Namespace
    uri MATH_URI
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

  class OrderedRoot < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaf, Leaf
    attribute :sections, :string, collection: true

    xml do
      element "root"
      ordered
      namespace StandocNs
      map_attribute "name", to: :name
      map_element "leaf", to: :leaf
      map_element "section", to: :sections
    end
  end

  # A child whose own mapping carries map_all: the plan compiler keeps
  # this shape interpretively. The parent row is declared against a
  # plan-compilable class, so the runtime value falls into the nested
  # row's interpretive fallback.
  class BaseChild < Lutaml::Model::Serializable
    attribute :label, :string

    xml do
      element "child"
      map_attribute "label", to: :label
    end
  end

  class RawChild < BaseChild
    attribute :content, :string

    xml do
      element "child"
      map_attribute "label", to: :label
      map_all to: :content
    end
  end

  class RawParent < Lutaml::Model::Serializable
    attribute :child, BaseChild

    xml do
      element "parent"
      map_element "child", to: :child
    end
  end
end

RSpec.describe "XML plan document bridge" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def strip_declaration(xml)
    xml.sub(/\A<\?xml[^>]*\?>\s*/, "")
  end

  def interpretive(instance, options = {})
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    instance.to_xml(options.dup)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def plan_for(instance)
    Lutaml::Xml::Leptris::PlanCompiler.compile(
      instance.class, Lutaml::Model::Config.default_register
    )
  end

  def wrapped_document(native)
    context = Moxml::Context.new(:leptris)
    adapter = context.config.adapter
    adapter.register_mint_klasses!(native, hot: true) if
      adapter.respond_to?(:register_mint_klasses!)
    Moxml::Wrappers::Document.new(native, context)
  end

  let(:options) do
    { declaration: true, encoding: "UTF-8", escape_entities: true,
      indent: 0 }
  end

  let(:instance) do
    PlanDocumentBridgeSpec::OrderedRoot.new(
      name: "n",
      sections: %w[s1 s2],
      leaf: PlanDocumentBridgeSpec::Leaf.new(
        v: "a",
        island: PlanDocumentBridgeSpec::Island.new(v: "m"),
      ),
    )
  end

  describe ".call_document" do
    it "emits a live native document matching the serialized model" do
      plan = plan_for(instance)

      doc = Lutaml::Xml::Leptris::PlanSerializer.call_document(
        instance, plan, nil, options: { escape_entities: true },
      )

      expect(doc).to be_a(::Leptris::XML::Document)
      expect(strip_declaration(doc.to_xml(indent: 0)).strip)
        .to eq(strip_declaration(instance.to_xml(options.dup)).strip)
    end

    it "keeps namespace identity on nested islands and their namespace opt-outs" do
      plan = plan_for(instance)
      doc = Lutaml::Xml::Leptris::PlanSerializer.call_document(
        instance, plan, nil, options: { escape_entities: true },
      )
      wrapper = wrapped_document(doc)

      island = wrapper.root.at_xpath(
        "./*[local-name()='leaf']/*[local-name()='island']",
      )
      expect(island).not_to be_nil
      expect(island.namespace&.href).to eq(PlanDocumentBridgeSpec::MATH_URI)

      duplicated = island.dup
      expect(duplicated.to_xml).to include(
        %(<island xmlns="#{PlanDocumentBridgeSpec::MATH_URI}">),
      )
      expect(duplicated.to_xml).not_to include('xmlns="" xmlns=""')
    end

    it "treats an ordered constructed model with element_order as constructed" do
      built = PlanDocumentBridgeSpec::OrderedRoot.new do |root|
        root.name "n"
        root.leaf PlanDocumentBridgeSpec::Leaf.new(
          v: "a",
          island: PlanDocumentBridgeSpec::Island.new(v: "m"),
        )
      end
      expect(built.element_order).not_to be_nil

      plan = plan_for(built)
      expected = interpretive(built, options)
      out = Lutaml::Xml::Leptris::PlanSerializer.call(
        built, plan, nil, pretty: false, options: options.dup,
      )

      expect(out).not_to be_nil
      expect(out).to eq(expected)
    end

    it "falls back per child for a nested value whose class has no plan" do
      child = PlanDocumentBridgeSpec::RawChild.new(label: "l", content: "<b>x</b>")
      parent = PlanDocumentBridgeSpec::RawParent.new(child: child)
      plan = plan_for(parent)
      expect(
        Lutaml::Xml::Leptris::PlanCompiler.compile(
          PlanDocumentBridgeSpec::BaseChild,
          Lutaml::Model::Config.default_register,
        ),
      ).not_to be_nil
      expect(
        Lutaml::Xml::Leptris::PlanCompiler.compile(
          PlanDocumentBridgeSpec::RawChild,
          Lutaml::Model::Config.default_register,
        ),
      ).to be_nil

      out = Lutaml::Xml::Leptris::PlanSerializer.call(
        parent, plan, nil, pretty: false,
                              options: { escape_entities: true },
      )

      expect(out).to be_a(String)
      expect(out).to eq(interpretive(parent, escape_entities: true))
    end
  end

  describe ".from_document" do
    it "hydrates the model from the emitted native document" do
      plan = plan_for(instance)
      doc = Lutaml::Xml::Leptris::PlanSerializer.call_document(
        instance, plan, nil, options: { escape_entities: true },
      )

      hydrated = Lutaml::Xml::Leptris::PlanWalk.from_document(
        PlanDocumentBridgeSpec::OrderedRoot, doc,
      )

      expect(hydrated).to be_a(PlanDocumentBridgeSpec::OrderedRoot)
      expect(hydrated.name).to eq("n")
      expect(hydrated.sections).to eq(%w[s1 s2])
      expect(hydrated.leaf.v).to eq("a")
      expect(hydrated.leaf.island.v).to eq("m")
    end

    it "hydrates from a Moxml wrapper over the native document" do
      plan = plan_for(instance)
      doc = Lutaml::Xml::Leptris::PlanSerializer.call_document(
        instance, plan, nil, options: { escape_entities: true },
      )
      wrapper = wrapped_document(doc)

      hydrated = Lutaml::Xml::Leptris::PlanWalk.from_document(
        PlanDocumentBridgeSpec::OrderedRoot, wrapper,
      )

      expect(hydrated).to be_a(PlanDocumentBridgeSpec::OrderedRoot)
      expect(hydrated.leaf.island.v).to eq("m")
    end

    it "returns nil when the document is not a native document" do
      expect(
        Lutaml::Xml::Leptris::PlanWalk.from_document(
          PlanDocumentBridgeSpec::OrderedRoot, "<root/>",
        ),
      ).to be_nil
    end
  end
end
