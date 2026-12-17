# frozen_string_literal: true

require "spec_helper"

RSpec.describe "XML plan serializer: namespace walk" do
  let(:item_class) do
    stub_const("WalkOnceNs", Class.new(Lutaml::Xml::Namespace) do
      uri "http://example.com/walk-once"
    end)
    stub_const("WalkOnceItem", Class.new(Lutaml::Model::Serializable) do
      attribute :text, :string, collection: true

      xml do
        element "item"
        namespace WalkOnceNs
        mixed_content
        map_content to: :text
      end
    end)
  end

  let(:list_class) do
    item_class
    stub_const("WalkOnceList", Class.new(Lutaml::Model::Serializable) do
      attribute :item, WalkOnceItem, collection: true

      xml do
        element "list"
        namespace WalkOnceNs
        mixed_content
        map_element "item", to: :item
      end
    end)
  end

  let(:namespaces) do
    Lutaml::Xml::Leptris::PlanSerializer.singleton_class.const_get(:Namespaces)
  end

  around do |example|
    old = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = old
  end

  # Checks made while serializing a list of `count` items.
  def checks_for(count)
    xml = "<list xmlns=\"http://example.com/walk-once\">#{'<item>a</item>' * count}</list>"
    list = list_class.from_xml(xml)
    checks = 0
    allow(namespaces).to receive(:new).and_wrap_original do |build, *args|
      build.call(*args).tap do |context|
        allow(context).to receive(:check).and_wrap_original do |check, form|
          checks += 1
          check.call(form)
        end
      end
    end
    expect(list.to_xml.scan("<item>").size).to eq(count)
    checks
  end

  it "does not walk a plan tree again for each element written" do
    few = checks_for(2)
    expect(few).to be_positive
    expect(checks_for(20)).to eq(few)
  end
end
