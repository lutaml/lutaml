# frozen_string_literal: true

require "spec_helper"

module LutamlModelForwardReferenceSpec
  class Parent < Lutaml::Model::Serializable
    attribute :child, "LutamlModelForwardReferenceSpec::Child"
  end

  class Child < Lutaml::Model::Serializable
    attribute :name, :string
  end
end

RSpec.describe "forward-referenced attribute type resolution" do
  it "does not poison the resolver cache while the class is being defined" do
    expect(LutamlModelForwardReferenceSpec::Parent.attributes[:child].type)
      .to eq(LutamlModelForwardReferenceSpec::Child)
  end

  it "builds the nested model after the referenced constant exists" do
    parent = LutamlModelForwardReferenceSpec::Parent.new(
      child: { name: "x" },
    )

    expect(parent.child).to be_a(LutamlModelForwardReferenceSpec::Child)
    expect(parent.child.name).to eq("x")
  end
end
