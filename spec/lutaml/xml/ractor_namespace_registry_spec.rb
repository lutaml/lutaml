# frozen_string_literal: true

require "spec_helper"

module RactorNamespaceRegistrySpecProbe
  class ProbeNamespace < Lutaml::Xml::Namespace
    uri "http://example.com/ractor-probe-ns"
    uri_aliases "http://example.com/ractor-probe-ns/"
    prefix_default "rpn"
  end

  CANONICAL_URI = "http://example.com/ractor-probe-ns"
  ALIAS_URI = "http://example.com/ractor-probe-ns/"
end

# The registry is per Ractor and its hashes are mutable, so a worker
# starts from an empty registry. The main context publishes a shareable
# `{uri => class}` snapshot of its named classes and the worker merges
# it (lutaml/lutaml#1917): without it a worker answered nil for a
# namespace class the main Ractor defined.
RSpec.describe "NamespaceClassRegistry in a worker Ractor" do
  let(:ns_class) { RactorNamespaceRegistrySpecProbe::ProbeNamespace }
  let(:canonical_uri) { RactorNamespaceRegistrySpecProbe::CANONICAL_URI }
  let(:alias_uri) { RactorNamespaceRegistrySpecProbe::ALIAS_URI }

  before do
    Lutaml::Xml::NamespaceClassRegistry.instance.clear!
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
  end

  def registry
    Lutaml::Xml::NamespaceClassRegistry
  end

  it "returns the namespace class the main Ractor registered" do
    registry.instance.register_named(ns_class)

    port = Ractor::Port.new
    Ractor.new(port, ns_class, canonical_uri) do |result_port, klass, uri|
      found = Lutaml::Xml::NamespaceClassRegistry.instance.find_by_uri_or_alias(uri)
      result_port.send([:ok, found.equal?(klass), found&.uri])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, same_class, uri = port.receive
    expect(status).to eq(:ok)
    expect(same_class).to be(true)
    expect(uri).to eq(canonical_uri)
  end

  it "resolves a namespace alias URI in a worker Ractor" do
    registry.instance.register_named(ns_class)

    port = Ractor::Port.new
    Ractor.new(port, ns_class, alias_uri) do |result_port, klass, uri|
      found = Lutaml::Xml::NamespaceClassRegistry.instance.find_by_uri_or_alias(uri)
      result_port.send([:ok, found.equal?(klass)])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, same_class = port.receive
    expect(status).to eq(:ok)
    expect(same_class).to be(true)
  end

  it "returns the named class from get_or_create in a worker Ractor" do
    registry.instance.register_named(ns_class)

    port = Ractor::Port.new
    Ractor.new(port, ns_class, canonical_uri) do |result_port, klass, uri|
      found = Lutaml::Xml::NamespaceClassRegistry.instance.get_or_create(
        uri: uri,
        prefix: "rpn",
        element_form_default: :unqualified,
        attribute_form_default: :unqualified,
        element_form_default_set: false,
      )
      result_port.send([:ok, found.equal?(klass)])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, same_class = port.receive
    expect(status).to eq(:ok)
    expect(same_class).to be(true)
  end
end
