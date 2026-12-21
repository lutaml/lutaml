# frozen_string_literal: true

require "spec_helper"
require "timeout"

RSpec.describe "Lutaml::Model::AdapterResolver from a non-main Ractor" do
  it "resolves a yaml adapter in a worker Ractor" do
    expected = Lutaml::Model::AdapterResolver.adapter_for(:yaml).name
    probe = proc { Lutaml::Model::AdapterResolver.adapter_for(:yaml).name }
    ractor = Ractor.new(&probe)
    got = Timeout.timeout(10) do
      defined?(Ractor::Port) ? ractor.value : ractor.take
    end
    expect(got).to eq expected
  end

  it "resolves a fixed-class adapter in a worker Ractor" do
    expected = Lutaml::Model::AdapterResolver.adapter_for(:jsonl).name
    probe = proc { Lutaml::Model::AdapterResolver.adapter_for(:jsonl).name }
    ractor = Ractor.new(&probe)
    got = Timeout.timeout(10) do
      defined?(Ractor::Port) ? ractor.value : ractor.take
    end
    expect(got).to eq expected
  end
end
