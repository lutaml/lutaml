# frozen_string_literal: true

require "spec_helper"

# Global read-only model content — the compiled state seeds, raw readers,
# content scanners and register accessors — is class-level and therefore
# shared across Ractors: the main Ractor compiles it, every worker reads
# the already-defined methods, and the per-Ractor caches are gone. A
# worker never compiles (Ruby 4.1 forbids modifying a class another
# Ractor created — lutaml#1853), so a worker that reaches a seed the main
# Ractor never published fails with the instruction instead.
module RactorGlobalStateSpecProbe
  class Published
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :items, :string, collection: true

    hsh do
      map "name", to: :name
      map "items", to: :items
    end
  end

  # Never hydrated by the main Ractor before the worker reaches it.
  class Unpublished
    include Lutaml::Model::Serialize

    attribute :name, :string

    hsh do
      map "name", to: :name
    end
  end

  class Grown
    include Lutaml::Model::Serialize

    attribute :name, :string

    hsh do
      map "name", to: :name
    end
  end

  # The XML transform compiles its own seeds on the model class — the
  # unmatched-rule nil seed and the unmapped absent seed — which publish
  # with the state seeds.
  class XmlPublished
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :age, :integer

    xml do
      root "thing"
      map_element "name", to: :name
      map_element "age", to: :age
    end
  end

  class XmlUnpublished
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      root "thing"
      map_element "name", to: :name
    end
  end

  WALK_SEED = :__init_walk_state_defaults_default

  def self.hydrate_published
    model = Published.from_hash({ "name" => "worker", "items" => ["a"] })
    [model.name, model.items, Published.walk_state_defaults_name!(:default)]
  end

  def self.parse_published
    model = XmlPublished.from_xml("<thing><name>worker</name></thing>")
    [model.name, model.age]
  end

  def self.parse_unpublished
    XmlUnpublished.from_xml("<thing><name>worker</name></thing>").name
  rescue Lutaml::Model::Error => e
    e.message
  end
end

def ractor_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "global read-only model state across Ractors" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "compiles the state seeds in the main Ractor and reads them from a worker" do
    RactorGlobalStateSpecProbe::Published.from_hash({ "name" => "main" })
    seeds = %i[
      __init_state_defaults_default
      __init_sparse_state_defaults_default
      __init_walk_state_defaults_default
    ]
    compiled_in_main = seeds.count do |seed|
      RactorGlobalStateSpecProbe::Published.method_defined?(seed, false)
    end
    expect(compiled_in_main).to be_positive

    got = ractor_value(Ractor.new do
      RactorGlobalStateSpecProbe.hydrate_published
    end)

    expect(got[0]).to eq("worker")
    expect(got[1]).to eq(["a"])
    expect(got[2]).to eq(:__init_walk_state_defaults_default)
    # The worker compiled nothing: the seeds it read are the ones the main
    # Ractor defined (the names hash is main-only bookkeeping).
    expect(RactorGlobalStateSpecProbe::Published.instance_variable_get(:@state_defaults_names)[:walk])
      .to include(default: RactorGlobalStateSpecProbe::WALK_SEED)
  end

  it "never leaks a raw IsolationError when a worker must compile" do
    # The main Ractor owns instances of the class but never hydrated it,
    # so the walk seed is not published; whether Ruby lets the worker
    # compile it is Ruby's call (4.1 refuses) — either way the contract is
    # the same: success, or the instruction to publish from main.
    RactorGlobalStateSpecProbe::Unpublished.new(name: "main")
    outcome = ractor_value(Ractor.new do
      
      RactorGlobalStateSpecProbe::Unpublished.from_hash({ "name" => "worker" }).name
    rescue Lutaml::Model::Error => e
      e.message
      
    end)
    expect(outcome).to eq("worker").or(include("main Ractor"))

    # Publishing from main is the fix: hydrate once in main, then the
    # worker reads the compiled seed without compiling.
    RactorGlobalStateSpecProbe::Unpublished.from_hash({ "name" => "main" })
    expect(
      ractor_value(Ractor.new do
        RactorGlobalStateSpecProbe::Unpublished.from_hash({ "name" => "worker" }).name
      end),
    ).to eq("worker")
  end

  it "publishes every seed with publish_ractor_state!" do
    klass = RactorGlobalStateSpecProbe::Published
    klass.publish_ractor_state!
    %i[
      __init_state_defaults_default
      __init_sparse_state_defaults_default
      __init_walk_state_defaults_default
      __lutaml_content_scan_default
    ].each do |seed|
      expect(klass.method_defined?(seed, false)).to be(true)
    end
    expect(klass.publish_ractor_state!).to be_nil
  end

  it "publishes the XML transform's seeds with the state seeds" do
    klass = RactorGlobalStateSpecProbe::XmlPublished
    klass.publish_ractor_state!
    expect(klass.instance_methods(false).grep(/\A__lutaml_xml_/)).not_to be_empty

    got = ractor_value(Ractor.new do
      RactorGlobalStateSpecProbe.parse_published
    end)

    expect(got).to eq(["worker", nil])
  end

  it "instructs publication when a worker reaches an unpublished XML seed" do
    outcome = ractor_value(Ractor.new do
      RactorGlobalStateSpecProbe.parse_unpublished
    end)
    expect(outcome).to eq("worker").or(include("main Ractor"))

    # Publishing from main is the fix, exactly as for the state seeds.
    RactorGlobalStateSpecProbe::XmlUnpublished.publish_ractor_state!
    expect(
      ractor_value(Ractor.new do
        RactorGlobalStateSpecProbe::XmlUnpublished
          .from_xml("<thing><name>worker</name></thing>").name
      end),
    ).to eq("worker")
  end

  it "recompiles every seed after a late attribute declaration" do
    grown = RactorGlobalStateSpecProbe::Grown
    grown.from_hash({ "name" => "first" })
    expect(grown.method_defined?(RactorGlobalStateSpecProbe::WALK_SEED, false)).to be(true)

    # A post-hoc declaration invalidates every compiled seed — the walk
    # seed included, which the per-Ractor caches used to leave stale.
    grown.attribute :late, :string
    expect(grown.method_defined?(RactorGlobalStateSpecProbe::WALK_SEED, false)).to be(false)

    expect(grown.from_hash({ "name" => "second" }).name).to eq("second")
    expect(grown.method_defined?(RactorGlobalStateSpecProbe::WALK_SEED, false)).to be(true)
    # The recompiled seed knows the late attribute.
    expect(grown.new(name: "third", late: "z").late).to eq("z")
  end
end
