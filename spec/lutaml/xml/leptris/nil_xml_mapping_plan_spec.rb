# frozen_string_literal: true

require "spec_helper"

# A deferred/lazy model can answer nil for its :xml mapping until its
# element class is loaded (Mml::LazyElements::DeferredClass does this by
# design). Plan compilation must answer nil for that model instead of
# raising NoMethodError on the nil mapping, and a parent row embedding it
# must still compile as a per-node :child_deferred island.
module NilXmlMappingPlanSpec
  class Deferred < Lutaml::Model::Serializable
    attribute :name, :string

    def self.mappings_for(format, register = nil)
      return nil if format.to_sym == :xml

      super
    end

    xml do
      element "deferred"
      map_attribute "name", to: :name
    end
  end

  class Parent < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :child, Deferred

    xml do
      element "parent"
      map_element "title", to: :title
      map_element "child", to: :child
    end
  end
end

RSpec.describe "XML plan compilation with a nil XML mapping" do
  it "returns nil for a model whose XML mapping is unavailable" do
    expect(
      Lutaml::Xml::Leptris::PlanCompiler.compile(
        NilXmlMappingPlanSpec::Deferred, :default
      ),
    ).to be_nil
  end

  it "compiles a parent with a nil-mapping child as child_deferred" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      NilXmlMappingPlanSpec::Parent, :default
    )

    expect(plan).not_to be_nil
    child_row = plan[:rows].find { |row| row[1].name == :child }
    expect(child_row).not_to be_nil
    expect(child_row[2]).to eq(:child_deferred)
  end
end
