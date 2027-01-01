# frozen_string_literal: true

require_relative "../../spec_helper"

module KeyValueComplementSupportSpec
  class Record < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer

    json do
      map :name, to: :name
      map :count, to: :count
    end
  end

  class WideRecord < Lutaml::Model::Serializable
    attribute :a, :string
    attribute :b, :string
    attribute :c, :string
    attribute :d, :string

    json do
      map "a", to: :a
      map "b", to: :b
      map "c", to: :c
      map "d", to: :d
    end
  end
end

RSpec.describe Lutaml::KeyValue::ComplementSupport do
  def complement_path_calls(&block)
    calls = []
    names = %i[
      claimed_keys_from_rules claimed_keys_from_rows assign_unknown_fields
    ]
    trace = TracePoint.new(:call) do |tp|
      next unless tp.defined_class == described_class
      next unless names.include?(tp.method_id)

      calls << tp.method_id
    end
    trace.enable(&block)
    calls
  end

  it "keeps the all-mapped Ruby parse off the claimed-key allocation path" do
    lutaml = Lutaml::Model::Config.native_kv_lane
    begin
      Lutaml::Model::Config.native_kv_lane = :ruby
      KeyValueComplementSupportSpec::Record.from_json(
        '{"name":"a","count":1}',
      )
      calls = complement_path_calls do
        parsed = KeyValueComplementSupportSpec::Record.from_json(
          '{"name":"a","count":1}',
        )
        expect(parsed.complement).to be_nil
      end
      expect(calls).to be_empty
    ensure
      Lutaml::Model::Config.native_kv_lane = lutaml
    end
  end

  it "captures unknown fields from rule-keyed and group-frame parses" do
    lutaml = Lutaml::Model::Config.native_kv_lane
    begin
      Lutaml::Model::Config.native_kv_lane = :ruby
      parsed = KeyValueComplementSupportSpec::Record.from_json(
        '{"name":"a","extra":2,"nested":{"x":1}}',
      )
      expect(parsed.complement.unknown_fields)
        .to eq("extra" => 2, "nested" => { "x" => 1 })

      mapping = KeyValueComplementSupportSpec::Record
        .mappings_for(:json, :default)
      instance = KeyValueComplementSupportSpec::Record.new
      calls = complement_path_calls do
        described_class.attach(
          instance, { "name" => "a", "extra" => 3 },
          mapping, mapping.mappings(:default), :json
        )
      end
      expect(instance.complement.unknown_fields).to eq("extra" => 3)
      expect(calls).not_to include(:claimed_keys_from_rules)
    ensure
      Lutaml::Model::Config.native_kv_lane = lutaml
    end
  end

  it "captures unknown fields on the large-product claimed-hash path" do
    lutaml = Lutaml::Model::Config.native_kv_lane
    begin
      Lutaml::Model::Config.native_kv_lane = :ruby
      data = { "a" => "1", "b" => "2", "c" => "3", "d" => "4" }
      13.times { |index| data["extra#{index}"] = index }
      parsed = KeyValueComplementSupportSpec::WideRecord.from_json(
        JSON.generate(data),
      )
      expect(parsed.a).to eq("1")
      expect(parsed.complement.unknown_fields.size).to eq(13)
      expect(parsed.complement.unknown_fields["extra12"]).to eq(12)
    ensure
      Lutaml::Model::Config.native_kv_lane = lutaml
    end
  end

  it "captures unknown fields through the native plan-row path" do
    skip "lutaml_rs extension does not advertise the KV plan lane" unless
      Lutaml::Native.plan_path_compatible?

    plan = Lutaml::Native.plan_for(
      KeyValueComplementSupportSpec::Record, :json, :default
    )
    expect(plan).to be_a(Lutaml::Native::PlanEntry)
    rows = plan.result.root_node.rows

    all_mapped = KeyValueComplementSupportSpec::Record.new
    described_class.assign_unknown_fields_from_plan_rows(
      all_mapped, { "name" => "a", "count" => 1 }, rows, :json
    )
    expect(all_mapped.complement).to be_nil

    unknown = KeyValueComplementSupportSpec::Record.new
    described_class.assign_unknown_fields_from_plan_rows(
      unknown, { "name" => "a", "extra" => 5 }, rows, :json
    )
    expect(unknown.complement.unknown_fields).to eq("extra" => 5)
  end

  it "matches native and Ruby lane complement capture from Hash input" do
    skip "lutaml_rs extension does not advertise the KV plan lane" unless
      Lutaml::Native.plan_path_compatible?

    lutaml = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    begin
      data = { "name" => "a", "extra" => 7, "nested" => { "x" => 2 } }

      Lutaml::Model::Config.native_kv_lane = :ruby
      ruby_model = KeyValueComplementSupportSpec::Record.from_hash(data)

      Lutaml::Model::Config.native_kv_lane = :native
      Lutaml::Model::Config.native_strict = true
      native_model = KeyValueComplementSupportSpec::Record.from_hash(data)

      expect(native_model.complement.unknown_fields)
        .to eq(ruby_model.complement.unknown_fields)
    ensure
      Lutaml::Model::Config.native_kv_lane = lutaml
      Lutaml::Model::Config.native_strict = strict
    end
  end
end
