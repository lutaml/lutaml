# frozen_string_literal: true

require "spec_helper"

# The schema-method registry is format-plugin state written at load time.
# Its blocks are not shareable, so the registry itself stays on the main
# context; the names it registered are global read-only content and are
# published as a frozen key set a worker reads (lutaml/lutaml#1912) — the
# introspection query used to reach into the registry and raise
# Ractor::IsolationError.
module RactorSchemaRegistrySpecProbe
  # Names every format registers (lutaml/xml, loaded by spec_helper) and
  # names nothing does: plain singleton methods and an unknown one.
  CANDIDATES = %i[
    to_xsd from_xml from_relaxng from_rnc target_namespace
    to_json to_yaml no_such_method
  ].freeze

  # Defined in a module so the registered block's self is shareable — the
  # way format plugins register their methods.
  def self.install!
    Lutaml::Model::Schema.register_method(:ractor_schema_registry_probe) { :probe }
  end
end

RSpec.describe "Lutaml::Model::Schema method registry in a worker Ractor" do
  def ractor_schema_registry_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "reports a registered schema method as registered" do
    skip_without_ractor_workers

    answers = ractor_schema_registry_value(Ractor.new do
      [Lutaml::Model::Schema.method_registered?(:to_xsd),
       Lutaml::Model::Schema.method_registered?(:from_xml)]
    end)

    expect(answers).to eq([true, true])
  end

  it "reports a plain singleton method and an unknown name as not registered" do
    skip_without_ractor_workers

    answers = ractor_schema_registry_value(Ractor.new do
      [Lutaml::Model::Schema.method_registered?(:to_json),
       Lutaml::Model::Schema.method_registered?(:no_such_method)]
    end)

    expect(answers).to eq([false, false])
  end

  it "answers exactly as the main context does" do
    skip_without_ractor_workers

    candidates = RactorSchemaRegistrySpecProbe::CANDIDATES
    expected = candidates.map { |name| Lutaml::Model::Schema.method_registered?(name) }
    answers = ractor_schema_registry_value(Ractor.new(candidates) do |names|
      names.map { |name| Lutaml::Model::Schema.method_registered?(name) }
    end)

    expect(answers).to eq(expected)
  end

  it "sees a method the main context registers after earlier workers ran" do
    skip_without_ractor_workers

    ractor_schema_registry_value(Ractor.new { Lutaml::Model::Schema.method_registered?(:to_xsd) })

    RactorSchemaRegistrySpecProbe.install!

    registered, called = ractor_schema_registry_value(Ractor.new do
      [
        Lutaml::Model::Schema.method_registered?(:ractor_schema_registry_probe),
        # The registered method itself is a shareable singleton: a worker
        # calls it, which is the point of registering it.
        Lutaml::Model::Schema.ractor_schema_registry_probe,
      ]
    end)

    expect(registered).to be(true)
    expect(called).to eq(:probe)
  end
end
