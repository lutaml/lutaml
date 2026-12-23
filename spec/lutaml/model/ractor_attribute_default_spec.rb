# frozen_string_literal: true

require "spec_helper"

module RactorAttributeDefaultSpecProbe
  class Defaulted
    include Lutaml::Model::Serialize

    attribute :lang, :string, default: -> { "en" }
    attribute :name, :string

    key_value do
      map "name", to: :name
    end
  end

  def self.run
    instance = Defaulted.new(name: "worker")
    [instance.lang, instance.name]
  end

  class Inventory
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :items, :string, collection: true, initialize_empty: true

    key_value do
      map "name", to: :name
      map "items", to: :items
    end
  end

  def self.run_implicit_collection
    instance = Inventory.new
    instance.items = %w[a b]
    [instance.name, instance.items]
  end
end

RSpec.describe "Ractor-safe attribute option defaults" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "evaluates a Proc default in a worker Ractor" do
    ractor = Ractor.new do
      RactorAttributeDefaultSpecProbe.run
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(result).to eq(["en", "worker"])
  end

  it "publishes a model with an implicit empty-collection default to worker Ractors" do
    # The implicit default Proc must be shareable: one unshareable default
    # fails the whole model's metadata publish and the worker crashes on
    # the generated setter (`nil.cast_value`).
    ractor = Ractor.new do
      RactorAttributeDefaultSpecProbe.run_implicit_collection
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(result).to eq([nil, %w[a b]])
  end
end
