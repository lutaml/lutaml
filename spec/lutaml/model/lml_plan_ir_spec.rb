# frozen_string_literal: true

require "spec_helper"
require "lutaml/model/lml"
require "json"

RSpec.describe Lutaml::Model::Lml::PlanIR do
  let(:lml) { Lutaml::Model::Lml }
  let(:rejected) { lml::RejectedError }

  let(:model) do
    stub_const("LmlPlanIrSpec::Item", Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      attribute :count, :integer
      json do
        map "name", to: :name
        map "count", to: :count
      end
    end)
    LmlPlanIrSpec::Item
  end

  let(:plan) { lml.export_plan(model) }

  def refusal
    yield
    nil
  rescue rejected => e
    e
  end

  describe ".export_plan" do
    it "stamps the envelope with the plan IR identity and version" do
      tree = plan.to_h
      expect(tree["plan_ir"]).to eq(described_class::IR_ID)
      expect(tree["plan_version"]).to eq(described_class::VERSION)
      expect(tree["bundle"]).to eq(lml.export_bundle(model).to_h)
      expect(tree["bundle_checksum"]).to eq(lml.export_bundle(model).checksum)
    end

    it "is deterministic and round-trips through JSON and Hash" do
      from_json = described_class.load(plan.to_json)
      from_hash = described_class.load(plan.to_h)
      expect(from_json).to eq(plan)
      expect(from_hash).to eq(plan)
      expect(from_json.plan_version).to eq(described_class::VERSION)
      expect(from_json.bundle.checksum).to eq(plan.bundle.checksum)
    end
  end

  describe "materialization" do
    it "imports a plan IR into fresh classes without the source constant" do
      holder = stub_const("LmlPlanIrHolder", Module.new)
      classes = lml.import_plan(plan.to_json, namespace: holder)
      klass = classes.fetch("LmlPlanIrSpec::Item@default")
      expect(klass).to equal(holder::LmlPlanIrSpec::Item)
      expect(klass.new(name: "n", count: 2).to_json)
        .to eq('{"name":"n","count":2}')
    end

    it "verifies materialization against the plan's bundle" do
      verified = described_class.verify_materialization(
        plan, namespace: stub_const("LmlPlanIrVerify", Module.new)
      )
      expect(verified.checksum).to eq(plan.bundle.checksum)
    end
  end

  describe "stale and mismatched IR refusal" do
    it "refuses a missing plan_version stamp loudly" do
      error = refusal { described_class.load(plan.to_h.except("plan_version")) }
      expect(error.reason).to eq(:unsupported_version)
      expect(error.location).to eq("/plan_version")
      expect(error.message).to include("no plan_version stamp")
      expect(error.import?).to be(true)
    end

    it "refuses an older (stale) plan_version" do
      error = refusal { described_class.load(plan.to_h.merge("plan_version" => 0)) }
      expect(error.reason).to eq(:unsupported_version)
      expect(error.location).to eq("/plan_version")
      expect(error.message).to include("stale plan IR version 0")
    end

    it "refuses a newer or mismatched plan_version" do
      error = refusal { described_class.load(plan.to_h.merge("plan_version" => 2)) }
      expect(error.reason).to eq(:unsupported_version)
      expect(error.location).to eq("/plan_version")
      expect(error.message).to include("mismatched")
    end

    it "refuses a non-integer stamp" do
      error = refusal { described_class.load(plan.to_h.merge("plan_version" => "1")) }
      expect(error.reason).to eq(:unsupported_version)
      expect(error.location).to eq("/plan_version")
    end

    it "refuses a mismatched bundle checksum" do
      tree = plan.to_h
      tree["bundle_checksum"] = "sha256:#{'0' * 64}"
      error = refusal { described_class.load(tree) }
      expect(error.reason).to eq(:checksum_mismatch)
      expect(error.location).to eq("/bundle_checksum")
    end

    it "refuses an unknown plan IR kind or envelope key" do
      bad_kind = refusal { described_class.load(plan.to_h.merge("plan_ir" => "other")) }
      expect(bad_kind.reason).to eq(:invalid_document)
      bad_key = refusal { described_class.load(plan.to_h.merge("future" => true)) }
      expect(bad_key.reason).to eq(:invalid_document)
    end

    it "refuses a stale document inside the wrapped bundle" do
      tree = JSON.parse(plan.to_json)
      tree["bundle"]["models"].each_value { |doc| doc["lml"] = 1 }
      error = refusal { described_class.load(tree) }
      expect(error.reason).to eq(:unsupported_version)
      expect(error.import?).to be(true)
    end

    it "makes import_bundle refuse a stale plan envelope loudly" do
      error = refusal do
        lml.import_bundle(plan.to_h.merge("plan_version" => 0))
      end
      expect(error.reason).to eq(:unsupported_version)
      expect(error.location).to eq("/plan_version")
      expect(error.import?).to be(true)
    end
  end
end
