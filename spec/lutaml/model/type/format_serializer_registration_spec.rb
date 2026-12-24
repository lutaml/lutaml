# frozen_string_literal: true

require "spec_helper"

module FormatSerializerRegistrationSpec
  class CustomString < Lutaml::Model::Type::String; end

  class Model
    include Lutaml::Model::Serialize

    attribute :name, CustomString

    xml do
      root "model"
      map_element "name", to: :name
    end

    key_value do
      map "name", to: :name
    end
  end
end

# A consumer may register a serializer proc whose self or captures are
# not shareable (e.g. the lambda relaton registers for its PlainDate
# type). Registration must not fail on such a proc: the entry stays in
# a main-only table and the lookup honours it, and when Ruby can
# convert the proc to a shareable equivalent workers resolve it too.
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

  it "publishes a shareable equivalent so non-main Ractors resolve it" do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    unless Ractor.respond_to?(:shareable_lambda)
      skip "Ractor.shareable_lambda is required"
    end
    skip_without_ractor_workers

    type_class = FormatSerializerRegistrationSpec::CustomString
    serializer = ->(instance) { "shared:#{instance.value}" }
    described_class.register_format_type_serializer(
      :json, type_class, to: serializer
    )

    expect(described_class.format_type_serializer_for(:json, type_class)[:to])
      .to equal(serializer)

    port = Ractor::Port.new
    Ractor.new(described_class, port) do |value_class, result_port|
      klass = FormatSerializerRegistrationSpec::CustomString
      entry = value_class.format_type_serializer_for(:json, klass)
      json = FormatSerializerRegistrationSpec::Model.new(name: "v").to_json
      result_port.send([:ok, entry[:to].call(klass.new("v")), json])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload[0]).to eq("shared:v")
    expect(payload[1]).to include("shared:v")
  end
end
