# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "lutaml/lml/format"

# lutaml/lutaml#1638: an attribute the document omits stays at its
# declared default and remains marked using-default on import, so the
# emitted realization does not grow default lines the source never
# carried. A document that spells the default out keeps it a set value.
RSpec.describe "LML default-valued attribute round trip" do
  let(:sequence_class) do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :char_direction, :string, default: "ltr"
      attribute :initial_value, :integer, default: 1
      attribute :increment, :integer, default: 1
      attribute :format, :string

      hsh do
        map "char_direction", to: :char_direction
        map "initial_value", to: :initial_value
        map "increment", to: :increment
        map "format", to: :format
      end
    end
    stub_const("DefaultRoundTripSequence", klass)
    klass
  end

  it "round-trips a constructed model byte-stably without materializing omitted defaults" do
    model = sequence_class.new(initial_value: 1, increment: 1, format: "decimal")
    text = model.to_lml

    expect(text).not_to include("char_direction")
    expect(sequence_class.from_lml(text).to_lml).to eq(text)
  end

  it "leaves an omitted defaulted attribute marked using-default on import" do
    source = "instance Data {\n  format = decimal\n}\n"
    parsed = sequence_class.from_lml(source)

    expect(parsed.char_direction).to eq("ltr")
    expect(parsed.using_default?(:char_direction)).to be(true)
    expect(parsed.to_lml).not_to include("char_direction")
  end

  it "keeps an explicit source value equal to the default" do
    source = "instance Data {\n  char_direction = ltr\n  format = decimal\n}"
    parsed = sequence_class.from_lml(source)

    expect(parsed.using_default?(:char_direction)).to be(false)
    expect(parsed.to_lml).to eq(source)
  end
end
