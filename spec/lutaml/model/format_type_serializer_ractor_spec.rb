# frozen_string_literal: true

require "spec_helper"

# A format type serializer is a Proc supplied by a format plugin (relaton's
# plain-date lambda among them); such a Proc is not Ractor-shareable, so
# registration must not try to make the registry shareable at all costs.
RSpec.describe "format type serializer registration" do
  it "accepts a serializer Proc that is not Ractor-shareable" do
    type = Class.new(Lutaml::Model::Type::Value)
    serializer = ->(value) { value.to_s }

    expect do
      Lutaml::Model::Type::Value.register_format_type_serializer(
        :xml, type, to: serializer, from: serializer
      )
    end.not_to raise_error
  end

  it "still resolves the registered serializer" do
    type = Class.new(Lutaml::Model::Type::Value)
    serializer = ->(value) { value.to_s }
    Lutaml::Model::Type::Value.register_format_type_serializer(
      :xml, type, to: serializer
    )

    expect(Lutaml::Model::Type::Value.format_type_serializer_for(:xml, type))
      .to include(to: serializer)
  end
end
