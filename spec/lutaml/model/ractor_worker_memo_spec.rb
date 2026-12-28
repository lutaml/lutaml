# frozen_string_literal: true

require "spec_helper"

module RactorWorkerMemoSpecProbe
  SCHEMA = <<~JSON
    {"$defs":{"Thing":{"type":"object","title":"Thing","properties":{"name":{"type":"string"},"nested":{"type":"object","title":"Nested","properties":{"id":{"type":"integer"}}}}}}}
  JSON
end

def ractor_worker_memo_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

def ractor_worker_json_schema_parser
  require "lutaml/model/schema/json_schema_parser"
  Lutaml::Model::Schema::JsonSchemaParser
rescue LoadError
  nil
end

# Module-level memo state the Ractor audit found without a non-main
# branch: the plan compiler's opt-out histogram, the JSON Schema
# parser's nested-class scratch, and the declaration-time Type.register
# (lutaml/lutaml#1905).
RSpec.describe "Worker-Ractor memo state" do
  before do
    skip_without_ractor_workers
    # Ruby 3.3 refuses a require by autoload in a worker; the
    # documented warm-up resolves them on the main Ractor (#1866).
    Lutaml.warm_for_ractors!
  end

  it "keeps the plan compiler's opt-out histogram in the worker's Context" do
    # Resolve the autoload in the main Ractor: a worker reuses the
    # loaded class (on Ruby 3.3 an autoload require from a worker is
    # refused, #1866).
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats
    previous = ENV.fetch("PLAN_COMPILE_STATS", nil)
    ENV["PLAN_COMPILE_STATS"] = "1"

    counts = ractor_worker_memo_value(Ractor.new do
      Lutaml::Xml::Leptris::PlanCompiler.opt_out!(:cycle)
      [Lutaml::Xml::Leptris::PlanCompiler.plan_stats[:cycle],
       Lutaml::Xml::Leptris::PlanCompiler.plan_stats.class.name]
    end)

    expect(counts).to eq([1, "Hash"])
    # The worker's count stays in its own Context.
    expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats[:cycle]).to eq(0)
  ensure
    ENV["PLAN_COMPILE_STATS"] = previous
  end

  it "keeps the JSON Schema parser's nested-class scratch per Ractor" do
    parser = ractor_worker_json_schema_parser
    skip "the json-schema gem is not installed" unless parser

    code = ractor_worker_memo_value(
      Ractor.new(RactorWorkerMemoSpecProbe::SCHEMA) do |schema|
        Lutaml::Model::Schema::JsonSchemaParser.generate(schema)
      end,
    )

    expect(code).to include("class Thing", "class Nested")
    expect(parser.nested_classes).to be_empty
  end

  it "refuses Type.register in a worker with the contract error" do
    Lutaml::Model::Type.lookup(:string)

    outcome = ractor_worker_memo_value(Ractor.new do
      Lutaml::Model::Type.register(:ractor_probe, Lutaml::Model::Type::String)
    rescue StandardError => e
      [e.class.name, e.message]
    end)

    expect(outcome.first).to eq("Lutaml::Model::Error")
    expect(outcome.last).to include("Type.register", ":ractor_probe")
  end
end
