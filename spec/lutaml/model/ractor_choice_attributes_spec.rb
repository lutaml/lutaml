# frozen_string_literal: true

require "spec_helper"

module RactorChoiceAttributesSpecProbe
  class DocumentState
    include Lutaml::Model::Serialize

    choice(min: 1, max: 2) do
      attribute :signed, :boolean
      attribute :unsigned, :boolean
    end
  end
end

def ractor_choice_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "Choice attributes in a non-main Ractor" do
  it "validates a model with choice groups in a worker Ractor" do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)

    # The class is defined and instantiated in the main Ractor first: the
    # published metadata snapshot is what a worker reconstructs from.
    expect(
      RactorChoiceAttributesSpecProbe::DocumentState.new(signed: true)
        .validate,
    ).to eq([])

    outcome = ractor_choice_value(Ractor.new do
      model = RactorChoiceAttributesSpecProbe::DocumentState.new(signed: true)
      [
        model.validate,
        RactorChoiceAttributesSpecProbe::DocumentState
          .choice_attributes.map { |choice| { min: choice.min, max: choice.max } },
      ]
    end)
    expect(outcome).to eq([[], [{ min: 1, max: 2 }]])
  end

  it "reports the choice violations from a worker Ractor" do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)

    outcome = ractor_choice_value(Ractor.new do
      model = RactorChoiceAttributesSpecProbe::DocumentState.new
      model.validate.map { |error| error.class.name }
    end)
    expect(outcome).to include("Lutaml::Model::ChoiceLowerBoundError")
  end
end
