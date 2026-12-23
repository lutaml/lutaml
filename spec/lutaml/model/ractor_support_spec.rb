# frozen_string_literal: true

require "spec_helper"

module RactorSupportSpecProbe
  class Generated
    Lutaml::Context.define_shareable_method(self, :answer) { 42 }
  end

  class Model
    include Lutaml::Model::Serialize

    attribute :title, :string
    attribute :count, :integer
    attribute :items, :string, collection: true
  end

  def self.run(which)
    case which
    when :config
      Lutaml::Model::Config.instance.default_register
    when :adapter_type
      Lutaml::Model::Config.json_adapter_type
    when :adapter_for
      Lutaml::Model::Config.adapter_for(:json).name
    when :fast_path
      Lutaml::Model::Config.instance.xml_plan_fast_path
    when :generated
      Generated.new.answer
    when :model_title
      Model.new(title: "y").title
    when :model_count
      Model.new(count: 5).count
    when :model_setter
      instance = Model.new
      instance.title = "z"
      instance.title
    when :model_items
      Model.new(items: ["a"]).items
    when :model_items_empty
      Model.new.items
    when :model_items_push
      instance = Model.new(items: ["a"])
      instance.items << "b"
      instance.items
    when :model_items_untouched
      Model.new.lutaml_attribute_untouched?(:items)
    when :isolated
      Lutaml::Model::Config.instance.default_register = :worker_only
      Lutaml::Model::Config.instance.default_register
    when :native_strict
      Lutaml::Model::Config.native_kv_lane = :native
      Lutaml::Model::Config.native_strict = true
      Lutaml::Native.hydrate_model(
        Model, :default, { "title" => "x" }, :json, {}
      )
    end
  end
end

def ractor_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

def ractor_result(which)
  ractor_value(Ractor.new(which) do |method_name|
    RactorSupportSpecProbe.run(method_name)
  end)
end

RSpec.describe "Ractor-safe configuration and generated methods" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  around do |example|
    previous_adapter_type = Lutaml::Model::Config.json_adapter_type
    previous_fast_path = Lutaml::Model::Config.instance.xml_plan_fast_path
    previous_default_register = Lutaml::Model::Config.instance.default_register
    example.run
  ensure
    Lutaml::Model::Config.json_adapter_type = previous_adapter_type
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast_path
    Lutaml::Model::Config.instance.default_register = previous_default_register
  end

  it "creates a per-Ractor Configuration seeded from the main Ractor" do
    Lutaml::Model::Config.instance.xml_plan_fast_path = false

    expect(ractor_result(:config)).to eq(:default)
    expect(ractor_result(:fast_path)).to be(false)
  end

  it "seeds adapter resolution state for non-main Ractors" do
    Lutaml::Model::Config.json_adapter_type = :standard

    expect(ractor_result(:adapter_type)).to eq(:standard)
    expect(ractor_result(:adapter_for)).to eq(
      "Lutaml::KeyValue::Adapter::Json::StandardAdapter",
    )
  end

  it "isolates a non-main Ractor's configuration changes" do
    expect(ractor_result(:isolated)).to eq(:worker_only)
    expect(Lutaml::Model::Config.instance.default_register).to eq(:default)
  end

  it "calls methods defined through define_shareable_method from a Ractor" do
    expect(ractor_result(:generated)).to eq(42)
  end

  it "initializes models and calls attribute accessors from a Ractor" do
    expect(ractor_result(:model_title)).to eq("y")
    expect(ractor_result(:model_count)).to eq(5)
    expect(ractor_result(:model_setter)).to eq("z")
  end

  it "reads and mutates a collection attribute from a Ractor" do
    expect(ractor_result(:model_items)).to eq(["a"])
    expect(ractor_result(:model_items_empty)).to eq(
      RactorSupportSpecProbe.run(:model_items_empty),
    )
    expect(ractor_result(:model_items_push)).to eq(["a", "b"])
    expect(ractor_result(:model_items_untouched)).to be(false)
  end

  it "exposes Context availability helpers" do
    expect(Lutaml::Context.available?).to be(true)
    expect(Lutaml::Context.main?).to be(true)
  end

  it "fails loudly for strict native lane in a worker Ractor" do
    raised = nil
    begin
      ractor_result(:native_strict)
    rescue StandardError => e
      raised = e
    end
    expect(raised).not_to be_nil
    cause = raised.cause || raised
    expect(cause).to be_a(Lutaml::Native::FallbackError)
    expect(cause.message).to match(/native KV lane runs only in the main Ractor/)
  end
end

module RactorSupportSpecCollectionProbe
  class Localized
    include Lutaml::Model::Serialize

    attribute :language_code, :string
  end

  class Localizations < Lutaml::Model::Collection
    instances :localized_concepts, Localized

    index_by :language_code
  end

  def self.run
    localizations = Localizations.new
    localizations.collection = [Localized.new(language_code: "eng")]

    [localizations.find_by(:language_code, "eng")&.language_code,
     localizations.size]
  end
end

RSpec.describe "Collection class-level configuration in a Ractor (lutaml#1854)" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "builds an indexed collection in a non-main Ractor" do
    value = ractor_value(Ractor.new do
      RactorSupportSpecCollectionProbe.run
    end)

    expect(value).to eq(["eng", 1])
  end
end
