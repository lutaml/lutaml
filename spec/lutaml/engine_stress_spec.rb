# frozen_string_literal: true

require "spec_helper"
require "open3"
require "lutaml/json/adapter/yeptris_adapter"

RSpec.describe "native engine stress runner" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:script) { File.join(repo_root, "scripts/ci/engine_stress.rb") }

  before do
    unless Lutaml::Json::Adapter::YeptrisAdapter.available?
      skip "yeptris is not available on this platform"
    end
    begin
      Moxml::Adapter.load(:leptris)
    rescue Moxml::AdapterError, LoadError
      skip "leptris is not available on this platform"
    end
  end

  it "runs bounded JSON load and XML hydration/emission stress loops" do
    env = {
      "STRESS_MODE" => "all",
      "STRESS_REPEATS" => "1",
      "STRESS_ITERATIONS" => "1",
      "STRESS_RECORDS" => "4",
      "STRESS_CHURN" => "50",
      "STRESS_GC_STRESS" => "0",
      "STRESS_COMPACT" => "0",
    }
    stdout, stderr, status = Open3.capture3(
      env, RbConfig.ruby, "-I", File.join(repo_root, "lib"), script,
      chdir: repo_root
    )

    expect(status).to be_success, "#{stdout}\n#{stderr}"
    expect(stdout).to include("engine-stress: json PASS")
    expect(stdout).to include("engine-stress: xml PASS")
    expect(stdout).to include("engine-stress: PASS mode=all")
  end
end
