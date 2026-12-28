# frozen_string_literal: true

require "spec_helper"

module ModelBoundAttributeNamespaceSpec
  class DocNamespace < Lutaml::Xml::Namespace
    uri "https://example.org/ns/doc"
    prefix_default "doc"
  end

  class Item
    attr_accessor :code

    def initialize(code: nil)
      @code = code
    end
  end

  # A mapper bound to a plain data class: parsing yields Item instances,
  # not Serializable ones, although the attribute type is a Serializable.
  class ItemMapper < Lutaml::Model::Serializable
    model Item

    attribute :code, :string

    xml do
      root "item"
      namespace DocNamespace
      map_element "code", to: :code
    end
  end

  class Root < Lutaml::Model::Serializable
    attribute :items, ItemMapper, collection: true

    xml do
      root "doc"
      namespace DocNamespace
      map_element "item", to: :items
    end
  end
end

RSpec.describe "a namespaced element bound to a model-backed Serializable" do
  let(:xml) do
    <<~XML
      <doc xmlns="https://example.org/ns/doc">
        <item><code>A</code></item>
        <item><code>B</code></item>
      </doc>
    XML
  end

  def parse
    if defined?(Lutaml::Model::AdapterScope)
      Lutaml::Model::AdapterScope.with(xml: :nokogiri) do
        ModelBoundAttributeNamespaceSpec::Root.from_xml(xml)
      end
    else
      ModelBoundAttributeNamespaceSpec::Root.from_xml(xml)
    end
  end

  it "parses the items" do
    root = parse

    expect(root.items.map(&:code)).to eq(%w[A B])
  end

  it "serializes the items back" do
    root = parse
    out = root.to_xml

    expect(out).to include(">A<", ">B<")
  end
end
