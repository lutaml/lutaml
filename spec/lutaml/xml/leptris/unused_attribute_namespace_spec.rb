# frozen_string_literal: true

require "spec_helper"

# The static plan tree carries every compiled attribute row, including
# optional attributes whose type namespace the instance never uses (a patched
# UnitsML attribute on an Mml::V3::Mrow, for example). Such an unused form must
# not mark the plan unspellable just because the instance's namespace needs do
# not declare it.
module UnusedAttributeNamespaceSpec
  class MathNs < Lutaml::Xml::W3c::XmlNamespace
    uri "http://www.w3.org/1998/Math/MathML"
    prefix_default "m"
  end

  class UnitsNs < Lutaml::Xml::W3c::XmlNamespace
    uri "https://schema.unitsml.org/unitsml/1.0"
    prefix_default "u"
  end

  UnitsString = Class.new(Lutaml::Model::Type::String) do
    xml { namespace UnitsNs }
  end

  class Mrow < Lutaml::Model::Serializable
    attribute :units, UnitsString
    attribute :text, :string

    xml do
      element "mrow"
      namespace MathNs
      map_attribute "units", to: :units
      map_element "mi", to: :text
    end
  end
end

RSpec.describe "unused attribute-row namespaces on the XML plan serializer" do
  let(:register) { Lutaml::Model::Config.default_register }
  let(:model) { UnusedAttributeNamespaceSpec::Mrow }

  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def interpretive_to_xml(instance)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    instance.to_xml
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  it "serializes when the optional namespaced attributes are absent" do
    instance = model.new(text: "x")
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(model, register)

    expect(plan).not_to be_nil
    expect(Lutaml::Xml::Leptris::PlanSerializer.call(instance, plan, register))
      .to eq(interpretive_to_xml(instance))
  end

  it "declares the namespace when a namespaced attribute is present" do
    instance = model.new(units: "kg", text: "x")
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(model, register)

    output = Lutaml::Xml::Leptris::PlanSerializer.call(instance, plan, register)
    expect(output).not_to be_nil
    expect(output).to include('xmlns="http://www.w3.org/1998/Math/MathML"')
    expect(output).to include('xmlns:u="https://schema.unitsml.org/unitsml/1.0"')
    expect(output).to include('u:units="kg"')
    expect(output).to include('<mi xmlns="">x</mi>')
  end
end
