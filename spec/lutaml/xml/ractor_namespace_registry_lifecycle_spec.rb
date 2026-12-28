# frozen_string_literal: true

require "spec_helper"

# Lifecycle cases for the #1917 seeding: a class the main context registers
# after workers already ran still reaches new workers; a worker's own
# registrations stay in its registry and are never published; a registry
# built by hand is not seeded.
module RactorNamespaceRegistryLifecycleProbe
  URI = "http://example.com/ractor-lifecycle/canonical"
  LATE_URI = "http://example.com/ractor-lifecycle/late"
  WORKER_ONLY_URI = "http://example.com/ractor-lifecycle/worker-only"

  class Seeded < Lutaml::Xml::Namespace
    uri URI
    prefix_default "lc"
  end

  class LateSeeded < Lutaml::Xml::Namespace
    uri LATE_URI
    prefix_default "late"
  end

  class WorkerOnly < Lutaml::Xml::Namespace
    uri WORKER_ONLY_URI
    prefix_default "wrk"
  end
end

RSpec.describe "NamespaceClassRegistry worker seeding lifecycle" do
  let(:registry) { Lutaml::Xml::NamespaceClassRegistry }

  before do
    registry.instance.register_named(
      RactorNamespaceRegistryLifecycleProbe::Seeded,
    )
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
  end

  it "reaches a class the main context registered after earlier workers ran" do
    port = Ractor::Port.new
    Ractor.new(port) do |result_port|
      # Only a value crosses the port: the registry itself is not shareable.
      result_port.send([:ok, !Lutaml::Xml::NamespaceClassRegistry.instance.nil?])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    expect(port.receive).to start_with(:ok)

    registry.instance.register_named(
      RactorNamespaceRegistryLifecycleProbe::LateSeeded,
    )

    late_uri = RactorNamespaceRegistryLifecycleProbe::LATE_URI
    port = Ractor::Port.new
    Ractor.new(port, RactorNamespaceRegistryLifecycleProbe::LateSeeded, late_uri) do |result_port, klass, uri|
      found = Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias(uri)
      result_port.send([:ok, found.equal?(klass)])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, same_class = port.receive
    expect(status).to eq(:ok)
    expect(same_class).to be(true)
  end

  it "keeps a worker's own registration local and publishes nothing" do
    snapshot_before = registry.shared_named_classes
    expect(Lutaml::Context.published?(snapshot_before)).to be(true)

    worker_only = RactorNamespaceRegistryLifecycleProbe::WorkerOnly
    worker_uri = RactorNamespaceRegistryLifecycleProbe::WORKER_ONLY_URI
    port = Ractor::Port.new
    Ractor.new(port, worker_only, worker_uri) do |result_port, klass, uri|
      found = Lutaml::Xml::NamespaceClassRegistry.instance
        .register_named(klass)
      resolved = Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias(uri)
      result_port.send([:ok, found.equal?(klass), resolved.equal?(klass)])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, registered, resolved = port.receive
    expect(status).to eq(:ok)
    expect(registered).to be(true)
    expect(resolved).to be(true)

    expect(registry.shared_named_classes).to equal(snapshot_before)
    expect(
      registry.instance.find_by_uri_or_alias(worker_uri),
    ).to be_nil
    expect(snapshot_before[:classes]).not_to have_key(worker_uri)
  end

  it "leaves a registry built by hand unseeded" do
    fresh = registry.new
    expect(
      fresh.find_by_uri_or_alias(RactorNamespaceRegistryLifecycleProbe::URI),
    ).to be_nil
  end
end
