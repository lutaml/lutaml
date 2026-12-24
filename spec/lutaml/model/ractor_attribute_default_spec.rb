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
end

RSpec.describe "Ractor-safe attribute option defaults" do
  before do
    skip_without_ractor_workers
  end

  it "evaluates a Proc default in a worker Ractor" do
    ractor = Ractor.new do
      RactorAttributeDefaultSpecProbe.run
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(result).to eq(["en", "worker"])
  end
end
