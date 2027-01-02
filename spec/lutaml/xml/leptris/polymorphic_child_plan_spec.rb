# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# A parent model whose nested child class carries polymorphic rows. The
# plan serializer cannot spell polymorphic rows, so the child plan must
# make the whole document fall back to the interpretive writer instead
# of being walked row-by-row and dropping the polymorphic children.
module PolymorphicChildPlanSpec
  class BaseItem < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "item"
      map_attribute "kind", to: :name
    end
  end

  class AlphaItem < BaseItem
    attribute :alpha, :string

    xml do
      element "item"
      map_attribute "kind", to: :name
      map_element "alpha", to: :alpha
    end
  end

  class BetaItem < BaseItem
    attribute :beta, :string

    xml do
      element "item"
      map_attribute "kind", to: :name
      map_element "beta", to: :beta
    end
  end

  class Container < Lutaml::Model::Serializable
    attribute :items, BaseItem, collection: true

    xml do
      element "container"
      map_element "item", to: :items, polymorphic: {
        attribute: "kind",
        class_map: {
          "alpha" => "PolymorphicChildPlanSpec::AlphaItem",
          "beta" => "PolymorphicChildPlanSpec::BetaItem",
        },
      }
    end
  end

  class Root < Lutaml::Model::Serializable
    attribute :container, Container

    xml do
      element "root"
      map_element "container", to: :container
    end
  end
end

RSpec.describe "Plan serializer nested polymorphic child fallback" do
  let(:xml) do
    <<~XML
      <root>
        <container>
          <item kind="alpha"><alpha>a</alpha></item>
          <item kind="beta"><beta>b</beta></item>
        </container>
      </root>
    XML
  end

  it "preserves polymorphic children of a nested model on to_xml" do
    parsed = PolymorphicChildPlanSpec::Root.from_xml(xml)
    output = parsed.to_xml

    expect(output).to include("<alpha>a</alpha>")
    expect(output).to include("<beta>b</beta>")

    reparsed = PolymorphicChildPlanSpec::Root.from_xml(output)
    expect(reparsed.container.items.map(&:class))
      .to eq([PolymorphicChildPlanSpec::AlphaItem,
              PolymorphicChildPlanSpec::BetaItem])
  end
end
