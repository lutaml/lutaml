# frozen_string_literal: true

require "spec_helper"
require "timeout"

RSpec.describe "Lutaml::Model::Config.instance from a non-main Ractor" do
  it "returns a Configuration instead of raising Ractor::IsolationError" do
    result =
      if defined?(Ractor::Port)
        port = Ractor::Port.new
        Ractor.new(port) { |p| p.send(Lutaml::Model::Config.instance.class.name) }
        Timeout.timeout(10) { port.receive }
      else
        Ractor.new { Lutaml::Model::Config.instance.class.name }.take
      end
    expect(result).to eq "Lutaml::Model::Configuration"
  end

  it "gives a worker the default register" do
    result =
      if defined?(Ractor::Port)
        port = Ractor::Port.new
        Ractor.new(port) { |p| p.send(Lutaml::Model::Config.instance.default_register) }
        Timeout.timeout(10) { port.receive }
      else
        Ractor.new { Lutaml::Model::Config.instance.default_register }.take
      end
    expect(result).to eq :default
  end

  it "keeps the main Ractor singleton identity" do
    a = Lutaml::Model::Config.instance
    b = Lutaml::Model::Config.instance
    expect(a).to equal(b)
  end
end
