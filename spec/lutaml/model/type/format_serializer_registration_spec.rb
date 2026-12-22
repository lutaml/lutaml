# frozen_string_literal: true

require "spec_helper"

# A consumer may register a serializer proc whose self or captures are
# not shareable (e.g. the lambda relaton registers for its PlainDate
# type). Registration must not fail on such a proc: the entry stays in
# a main-only table and the lookup honours it.
RSpec.describe Lutaml::Model::Type::Value, ".register_format_type_serializer" do
  it "accepts a serializer proc with a non-shareable self and honours it" do
    type_class = Class.new(Lutaml::Model::Type::String)
    captured = Object.new
    serializer = ->(instance) { "#{captured.class}:#{instance.value}" }

    expect do
      described_class.register_format_type_serializer(
        :xml, type_class, to: serializer
      )
    end.not_to raise_error

    found = described_class.format_type_serializer_for(:xml, type_class)
    expect(found[:to]).to equal(serializer)
  end
end
