# frozen_string_literal: true

require "spec_helper"
require "lutaml/json"

RSpec.describe "Lutaml::Json.detect_adapter" do
  it "prefers the yeptris engine over the json gem when the engine is available" do
    skip "yeptris engine not available on this platform" unless
      Lutaml::Json::Adapter::YeptrisAdapter.available?

    expect(Lutaml::Json.detect_adapter).to eq(:yeptris)
  end

  it "falls back to another adapter when the yeptris engine is unavailable" do
    allow(Lutaml::Json::Adapter::YeptrisAdapter).to receive(:available?)
      .and_return(false)

    expect(Lutaml::Json.detect_adapter).not_to eq(:yeptris)
  end
end
