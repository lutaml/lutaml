# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#1913: the legacy module-level configuration API
# (Lutaml::Model.configuration / .configure / .reset_configuration!) used
# to memoize a Configuration in a module ivar. A worker Ractor can neither
# read an unshareable ivar nor write one (Ractor::IsolationError), so the
# legacy API now delegates to the Ractor-aware Config: every Ractor holds
# its own Configuration, and a worker seeds it from the shareable snapshot
# the main Ractor publishes.
module RactorLegacyConfigurationSpecProbe
  # A setting that crosses the Ractor boundary through the snapshot.
  def self.read_min_nodes
    Lutaml::Model.configuration.native_kv_min_nodes
  end

  def self.read_min_nodes_through_config
    Lutaml::Model::Config.native_kv_min_nodes
  end

  def self.configure_locally(value)
    Lutaml::Model.configure do |config|
      config.native_kv_min_nodes = value
    end.native_kv_min_nodes
  end

  def self.read_after_reset
    Lutaml::Model.reset_configuration!
    Lutaml::Model.configuration.native_kv_min_nodes
  end
end

RSpec.describe "legacy Lutaml::Model configuration across Ractors" do
  around do |example|
    saved = Lutaml::Model.configuration.snapshot_state
    example.run
  ensure
    Lutaml::Model.configuration.restore_shared_state(saved)
    Lutaml::Model::Config.refresh_shared_state!
  end

  before do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
    # Every example starts from the defaults, so what a worker answers is
    # traceable to the publication under test and never to a leftover
    # configuration of another spec.
    Lutaml::Model.reset_configuration!
  end

  def worker_read(method, *args)
    ractor = Ractor.new(method, args) do |probe, arguments|
      RactorLegacyConfigurationSpecProbe.public_send(probe, *arguments)
    end
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "keeps no configuration state on the module" do
    expect(Lutaml::Model.configuration)
      .to equal(Lutaml::Model::Config.instance)
    expect(Lutaml::Model.instance_variable_defined?(:@configuration))
      .to be(false)
  end

  it "answers the defaults to a worker that main never configured" do
    expect(worker_read(:read_min_nodes)).to eq(16)
  end

  it "carries a setting main configured through the block API into a worker" do
    Lutaml::Model.configure do |config|
      config.native_kv_min_nodes = 42
    end

    expect(worker_read(:read_min_nodes)).to eq(42)
    expect(worker_read(:read_min_nodes_through_config)).to eq(42)
  end

  it "yields a worker its own configuration, not the main Ractor's" do
    Lutaml::Model.configure do |config|
      config.native_kv_min_nodes = 42
    end

    expect(worker_read(:configure_locally, 7)).to eq(7)
    expect(Lutaml::Model.configuration.native_kv_min_nodes).to eq(42)
  end

  it "scopes a worker's reset to that worker" do
    Lutaml::Model.configure do |config|
      config.native_kv_min_nodes = 42
    end

    # A worker cannot publish, so its reset re-seeds from the snapshot the
    # main Ractor published instead of changing global defaults.
    expect(worker_read(:read_after_reset)).to eq(42)
    expect(Lutaml::Model.configuration.native_kv_min_nodes).to eq(42)
  end

  it "republishes the defaults for workers when main resets" do
    Lutaml::Model.configure do |config|
      config.native_kv_min_nodes = 42
    end
    expect(worker_read(:read_min_nodes)).to eq(42)

    Lutaml::Model.reset_configuration!

    expect(worker_read(:read_min_nodes)).to eq(16)
  end
end
