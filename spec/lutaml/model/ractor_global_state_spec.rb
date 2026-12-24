# frozen_string_literal: true

require "spec_helper"

# Global read-only model state — the compiled state seeds, raw readers,
# content scanners and register accessors — is class-level and therefore
# shared across Ractors: the main Ractor compiles it and every worker
# reads the defined methods (or, for the state seeds, interprets the
# same published plan); a worker never modifies the class (Ruby 4.1
# forbids it — lutaml/lutaml#1853).
module RactorGlobalStateSpecProbe
  class Published
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :items, :string, collection: true

    key_value do
      map "name", to: :name
      map "items", to: :items
    end
  end

  # Never hydrated by the main Ractor before the worker reaches it.
  class Unpublished
    include Lutaml::Model::Serialize

    attribute :name, :string

    key_value do
      map "name", to: :name
    end
  end

  class Grown
    include Lutaml::Model::Serialize

    attribute :name, :string

    key_value do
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
      element "thing"
      map_element "name", to: :name
      map_element "age", to: :age
    end
  end

  class XmlUnpublished
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      element "thing"
      map_element "name", to: :name
    end
  end

  def self.hydrate_published
    model = Published.from_hash({ "name" => "worker", "items" => ["a"] })
    [model.name, model.items]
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

RSpec.describe "global read-only model state across Ractors" do
  before do
    skip_without_ractor_workers
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
  end

  it "compiles the state seeds in the main Ractor and reads them from a worker" do
    klass = RactorGlobalStateSpecProbe::Published
    klass.from_hash({ "name" => "main" })
    expect(klass.method_defined?(:__init_walk_state_defaults_default, false))
      .to be(true)

    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      result_port.send([:ok, RactorGlobalStateSpecProbe.hydrate_published])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq(["worker", ["a"]])
  end

  it "hydrates an unpublished model in a worker without a raw IsolationError" do
    # The main Ractor owns instances of the class but never hydrated it,
    # so the walk seed is not compiled; a worker either compiles it (Ruby
    # permits) or interprets the plan, never leaking Ractor::IsolationError.
    RactorGlobalStateSpecProbe::Unpublished.new(name: "main")
    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      result_port.send(
        [:ok, RactorGlobalStateSpecProbe::Unpublished
          .from_hash({ "name" => "worker" }).name],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq("worker")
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
    expect(klass.instance_methods(false).grep(/__lutaml_xml_/)).not_to be_empty

    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      result_port.send([:ok, RactorGlobalStateSpecProbe.parse_published])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq(["worker", nil])
  end

  it "does not leak a raw IsolationError when a worker reaches an unpublished XML seed" do
    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      result_port.send([:ok, RactorGlobalStateSpecProbe.parse_unpublished])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    if status == :ok
      expect(payload.first).to eq("worker")
    else
      expect(payload.first).to eq(Lutaml::Model::Error)
      expect(payload.last).to include("main Ractor")
    end

    # Publishing from main is the fix, exactly as for the state seeds.
    RactorGlobalStateSpecProbe::XmlUnpublished.publish_ractor_state!
    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      result_port.send(
        [:ok, RactorGlobalStateSpecProbe::XmlUnpublished
          .from_xml("<thing><name>worker</name></thing>").name],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload.first).to eq("worker")
  end

  it "recompiles every seed after a late attribute declaration" do
    grown = RactorGlobalStateSpecProbe::Grown
    grown.from_hash({ "name" => "first" })
    expect(grown.method_defined?(:__init_walk_state_defaults_default, false))
      .to be(true)

    # A post-hoc declaration invalidates every compiled seed — the walk
    # seed included.
    grown.attribute :late, :string
    expect(grown.method_defined?(:__init_walk_state_defaults_default, false))
      .to be(false)

    expect(grown.from_hash({ "name" => "second" }).name).to eq("second")
    expect(grown.method_defined?(:__init_walk_state_defaults_default, false))
      .to be(true)
    # The recompiled seed knows the late attribute.
    expect(grown.new(name: "third", late: "z").late).to eq("z")
  end
end
