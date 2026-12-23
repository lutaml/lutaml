# frozen_string_literal: true

require "spec_helper"

module RactorCustomMethodAritySpecProbe
  class Target
    def custom_method(_model, _value, _context); end
  end

  class Model
    include Lutaml::Model::Serialize

    attribute :name, :string

    key_value do
      map "name", to: :name, with: { from: :name_from }
    end

    def name_from(model, value)
      model.name = "ran:#{value}"
    end
  end
end

# MappingRule.custom_method_arity memoizes on the class in the main
# Ractor; a non-main Ractor resolving a custom from:/to: method used to
# raise Ractor::IsolationError writing that class instance variable.
RSpec.describe "Ractor-safe MappingRule.custom_method_arity" do
  before do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    # Publish the model's global read-only state in the main Ractor: a
    # worker may not modify a class another Ractor created (Ruby 4.1).
    RactorCustomMethodAritySpecProbe::Model.publish_ractor_state!
  end

  it "computes a custom method arity in a non-main Ractor" do
    port = Ractor::Port.new
    Ractor.new(
      RactorCustomMethodAritySpecProbe::Target,
      port,
    ) do |target, result_port|
      arity = Lutaml::Model::MappingRule.custom_method_arity(
        target, :custom_method
      )
      result_port.send([:ok, arity])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq(3)
  end

  it "deserializes a model with a custom from method in a non-main Ractor" do
    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      model = RactorCustomMethodAritySpecProbe::Model.from_json(
        '{"name":"v"}',
      )
      result_port.send([:ok, model.name])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq("ran:v")
  end
end
