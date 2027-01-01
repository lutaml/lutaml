# frozen_string_literal: true

require "spec_helper"

# A deferred/lazy element type answers nil from mappings_for(:xml) until its
# mapping is resolved on demand. The compiler must defer that child row to
# the interpretive lane (:child_deferred) instead of calling
# compilable_mapping? on nil.
module PlanCompilerNilMappingSpec
  class DeferredLeaf < Lutaml::Model::Serializable
    attribute :text, :string

    def self.mappings_for(format, register = nil)
      return nil if format.to_sym == :xml

      super
    end
  end

  class Parent < Lutaml::Model::Serializable
    attribute :leaf, DeferredLeaf

    xml do
      element "parent"
      map_element "leaf", to: :leaf
    end
  end
end

RSpec.describe "PlanCompiler with a nil child XML mapping" do
  let(:register) { Lutaml::Model::Config.default_register }

  it "returns nil for the class itself instead of raising" do
    expect do
      expect(Lutaml::Xml::Leptris::PlanCompiler.compile(
               PlanCompilerNilMappingSpec::DeferredLeaf, register,
             )).to be_nil
    end.not_to raise_error
  end

  it "compiles the parent with a deferred child row" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      PlanCompilerNilMappingSpec::Parent, register,
    )
    expect(plan).not_to be_nil
  end
end
