# frozen_string_literal: true

require "spec_helper"

RSpec.describe Lutaml::Xml::Decisions::Rules::ElementNamePrefixRule do
  subject(:rule) { described_class.new }

  let(:namespace_class) do
    Class.new(Lutaml::Xml::Namespace) do
      uri "http://example.com/ns"
      prefix_default "ex"
    end
  end

  def context_for(name, ns_class)
    element = Lutaml::Xml::DataModel::XmlElement.new(name, ns_class)
    Lutaml::Xml::Decisions::DecisionContext.new(
      element: element,
      mapping: nil,
      needs: Lutaml::Xml::NamespaceNeeds.new,
    )
  end

  describe "#priority" do
    it "runs before InheritFromParentRule" do
      inherit = Lutaml::Xml::Decisions::Rules::InheritFromParentRule.new
      expect(rule.priority).to be < inherit.priority
    end

    it "is the first rule of the default engine" do
      expect(Lutaml::Xml::Decisions::DecisionEngine.default.rules.first)
        .to be_a(described_class)
    end
  end

  describe "#applies?" do
    it "applies to a name that spells the namespace's prefix" do
      expect(rule.applies?(context_for("ex:properties", namespace_class)))
        .to be(true)
    end

    it "applies to a name that spells another prefix" do
      expect(rule.applies?(context_for("zz:properties", namespace_class)))
        .to be(true)
    end

    it "does not apply to a local name" do
      expect(rule.applies?(context_for("properties", namespace_class)))
        .to be(false)
    end

    it "does not apply to a URI-form name" do
      expect(rule.applies?(context_for("urn:example:ns:properties", namespace_class)))
        .to be(false)
      expect(rule.applies?(context_for("http://example.com/ns:properties",
                                       namespace_class)))
        .to be(false)
    end

    it "does not apply to an element without a namespace" do
      expect(rule.applies?(context_for("ex:properties", nil))).to be(false)
    end
  end

  describe "#decide" do
    it "declares the namespace under the prefix the name spells" do
      decision = rule.decide(context_for("zz:properties", namespace_class))

      expect(decision.uses_prefix?).to be(true)
      expect(decision.prefix).to eq("zz")
      expect(decision.namespace_class).to equal(namespace_class)
    end
  end

  describe "DecisionContext#element_name_prefix" do
    it "reads the prefix off the element's name" do
      expect(context_for("ex:properties", nil).element_name_prefix).to eq("ex")
      expect(context_for("properties", nil).element_name_prefix).to be_nil
      expect(context_for("urn:example:ns:properties", nil).element_name_prefix)
        .to be_nil
      expect(context_for("http://example.com/ns:properties", nil)
        .element_name_prefix).to be_nil
      expect(context_for(":properties", nil).element_name_prefix).to be_nil
    end
  end
end
