# frozen_string_literal: true

require "spec_helper"

# A named XmlNamespace class is global read-only content: the main context
# registers it, and the class object itself is Ractor-shareable. The
# registry holding it is mutable Context state and therefore per Ractor, so
# a worker's own registry has to be seeded from the published snapshot
# (lutaml/lutaml#1917) — before that it answered nil for every URI the main
# context had named.
module RactorNamespaceSeedSpecProbe
  URI = "http://example.com/ractor-seed/canonical"
  ALIAS_URI = "http://example.com/ractor-seed/"

  class Seeded < Lutaml::Xml::Namespace
    uri URI
    uri_aliases ALIAS_URI
    prefix_default "seed"
  end

  class LateSeeded < Lutaml::Xml::Namespace
    uri "http://example.com/ractor-seed/late"
    prefix_default "late"
  end

  # Registered by a worker into its own registry, never by the main
  # context: nothing about it may reach the published snapshot.
  class WorkerOnly < Lutaml::Xml::Namespace
    uri "http://example.com/ractor-seed/worker-only"
    prefix_default "wrk"
  end
end

def ractor_namespace_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "NamespaceClassRegistry in a worker Ractor" do
  before do
    Lutaml::Xml::NamespaceClassRegistry.instance.register_named(
      RactorNamespaceSeedSpecProbe::Seeded,
    )
  end

  it "keeps the registry per Ractor" do
    skip_without_ractor_workers

    main_registry = Lutaml::Xml::NamespaceClassRegistry.instance
    worker_registry = ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
    end)

    expect(worker_registry).to be_a(Lutaml::Xml::NamespaceClassRegistry)
    expect(worker_registry).not_to equal(main_registry)
  end

  it "returns the class the main context registered, by canonical URI" do
    skip_without_ractor_workers

    found = ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias(RactorNamespaceSeedSpecProbe::URI)
    end)

    expect(found).to equal(RactorNamespaceSeedSpecProbe::Seeded)
  end

  it "returns the class the main context registered, by alias URI" do
    skip_without_ractor_workers

    found = ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias(RactorNamespaceSeedSpecProbe::ALIAS_URI)
    end)

    expect(found).to equal(RactorNamespaceSeedSpecProbe::Seeded)
  end

  it "answers nil for a URI nothing declared" do
    skip_without_ractor_workers

    found = ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias("http://example.com/ractor-seed/undeclared")
    end)

    expect(found).to be_nil
  end

  it "reaches a class the main context registered after earlier workers ran" do
    skip_without_ractor_workers

    ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
    end)

    Lutaml::Xml::NamespaceClassRegistry.instance.register_named(
      RactorNamespaceSeedSpecProbe::LateSeeded,
    )

    found = ractor_namespace_value(Ractor.new do
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias("http://example.com/ractor-seed/late")
    end)

    expect(found).to equal(RactorNamespaceSeedSpecProbe::LateSeeded)
  end

  it "seeds a worker registry without publishing anything itself" do
    skip_without_ractor_workers

    published = Lutaml::Xml::NamespaceClassSnapshot.published
    expect(published).not_to be_nil
    expect(Lutaml::Context.published?(published)).to be(true)

    ractor_namespace_value(Ractor.new do
      # A worker may register into its OWN registry; it never publishes.
      Lutaml::Xml::NamespaceClassRegistry.instance.register_named(
        RactorNamespaceSeedSpecProbe::WorkerOnly,
      )
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias("http://example.com/ractor-seed/worker-only")
    end)

    # The worker resolved the class it registered itself…
    expect(Lutaml::Xml::NamespaceClassSnapshot.published).to equal(published)
    # …and nothing of it reached the main context.
    expect(
      Lutaml::Xml::NamespaceClassRegistry.instance
        .find_by_uri_or_alias("http://example.com/ractor-seed/worker-only"),
    ).to be_nil
    expect(published.value?("http://example.com/ractor-seed/worker-only")).to be(false)
  end

  it "leaves a registry built by hand unseeded" do
    # Seeding is the per-Ractor instance's concern: a registry a caller
    # constructs for itself keeps its own contents.
    registry = Lutaml::Xml::NamespaceClassRegistry.new

    expect(registry.find_by_uri_or_alias(RactorNamespaceSeedSpecProbe::URI)).to be_nil
  end
end
