# frozen_string_literal: true

require "spec_helper"
require "json"

# lutaml/lutaml#1646 / #1647: a String subclass stored in a :string
# attribute is string content on the wire — the JSON emission must quote
# it as a string (not read numeric-looking content as a JSON number) and
# the standard YAML emission must not tag the Ruby subclass.
RSpec.describe "String subclass emission on :string attributes" do
  let!(:value_class) do
    stub_const("StringSubclassSpecValue", Class.new(String))
  end

  let(:model_class) do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :text, :string
      attribute :items, :string, collection: true

      key_value do
        map "text", to: :text
        map "items", to: :items
      end
    end
    stub_const("StringSubclassSpecModel", klass)
    klass
  end

  it "emits a numeric String subclass as a JSON string on the standard adapter" do
    model = model_class.new(text: value_class.new("1"))
    json = Lutaml::Model::Config.with_adapter(json: :standard) { model.to_json }

    expect(json).to eq('{"text":"1"}')
  end

  it "emits a String subclass as a JSON string in a collection" do
    model = model_class.new(items: [value_class.new("2"), "1"])
    json = Lutaml::Model::Config.with_adapter(json: :standard) { model.to_json }

    expect(JSON.parse(json)).to eq("items" => %w[2 1])
  end

  it "emits a String subclass as a plain scalar on the standard YAML adapter" do
    model = model_class.new(text: value_class.new("hello"))
    yaml = Lutaml::Model::Config.with_adapter(yaml: :standard) { model.to_yaml }

    expect(yaml).to eq("---\ntext: hello\n")
    reloaded = Lutaml::Model::Config.with_adapter(yaml: :standard) do
      model_class.from_yaml(yaml)
    end
    expect(reloaded.text).to eq("hello")
  end

  it "emits the same plain YAML scalar through the default adapter" do
    model = model_class.new(text: value_class.new("hello"))

    expect(model.to_yaml).to eq("---\ntext: hello\n")
  end
end
