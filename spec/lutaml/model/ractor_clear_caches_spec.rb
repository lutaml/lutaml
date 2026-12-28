# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#1915: GlobalContext.clear_caches used to invalidate the
# native plan registry and the compiled leptris plans unconditionally —
# class-held tables owned by the MAIN Ractor, which a worker can neither
# read nor write (Ractor::IsolationError). A worker now clears its own
# Context-local caches and leaves the main Ractor's tables alone.
module RactorClearCachesSpecProbe
  class Thing
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      root "thing"
      map_element "name", to: :name
    end
  end

  def self.resolve
    Lutaml::Model::GlobalContext.resolve_type(:string)
    Lutaml::Model::GlobalContext.resolver.cache_stats[:size]
  end

  def self.clear
    Lutaml::Model::GlobalContext.clear_caches
    Lutaml::Model::GlobalContext.resolver.cache_stats[:size]
  end

  def self.clear_and_resolve
    Lutaml::Model::GlobalContext.clear_caches
    Lutaml::Model::GlobalContext.resolve_type(:string).name
  end

  def self.clear_native_plans
    Lutaml::Native.clear_cached_plans!
  end

  def self.invalidate_all_plans
    Lutaml::Xml::Leptris::PlanCompiler.invalidate_all!
  end

  def self.invalidate_plans_for(klass)
    Lutaml::Xml::Leptris::PlanCompiler.invalidate!(klass)
  end
end

RSpec.describe "GlobalContext.clear_caches in a worker Ractor" do
  before do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
  end

  def worker(probe, *args)
    ractor = Ractor.new(probe, args) do |operation, arguments|
      RactorClearCachesSpecProbe.public_send(operation, *arguments)
    end
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "clears the worker's own caches" do
    expect(worker(:resolve)).to eq(1)
    expect(worker(:clear)).to eq(0)
  end

  it "keeps resolving in the worker after a clear" do
    expect(worker(:clear_and_resolve)).to eq("Lutaml::Model::Type::String")
  end

  it "leaves the main Ractor's caches in place" do
    Lutaml::Model::GlobalContext.resolve_type(:string)
    before = Lutaml::Model::GlobalContext.resolver.cache_stats[:size]
    expect(before).to be_positive

    ractor = Ractor.new { RactorClearCachesSpecProbe.clear }
    ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(Lutaml::Model::GlobalContext.resolver.cache_stats[:size])
      .to eq(before)
  end

  it "leaves the main Ractor's compiled plans in place" do
    RactorClearCachesSpecProbe::Thing.from_xml("<thing><name>x</name></thing>")
    plans = Lutaml::Xml::Leptris::PlanCompiler::PLAN_CACHE
    before = plans.size

    worker(:invalidate_all_plans)
    worker(:invalidate_plans_for, RactorClearCachesSpecProbe::Thing)

    expect(Lutaml::Xml::Leptris::PlanCompiler::PLAN_CACHE.size).to eq(before)
  end

  it "answers a worker's native plan invalidation without touching class state" do
    expect(worker(:clear_native_plans)).to be_nil
    expect(Lutaml::Native.clear_cached_plans!).to be_nil
  end
end
