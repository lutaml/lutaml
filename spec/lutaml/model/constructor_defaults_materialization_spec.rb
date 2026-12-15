# frozen_string_literal: true

require "spec_helper"
require_relative "../../../lib/lutaml/model"

# lutaml/lutaml#1589: constructor-initialized attributes left at their
# declared default (static or proc) must remain tracked in @using_default
# (matching 0.8.219), so RenderPolicy#should_skip_default? omits them
# when render_default is false (the default). Values passed to .new (even
# when equal to the default) or assigned after construction clear the
# mark and serialize. lutaml/lutaml#1638: the deserialization lanes leave
# an omitted defaulted attribute marked the same way, so a parsed
# document and a constructor emit the same fields.
RSpec.describe "constructor default tracking" do
  let(:scalar_model) do
    Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      attribute :count, :integer, default: 5
      attribute :flag, :boolean, default: -> { false }
      attribute :items, :string, collection: true, default: -> { ["a"] }

      key_value do
        map "name", to: :name
        map "count", to: :count
        map "flag", to: :flag
        map "items", to: :items
      end
    end
  end

  let(:render_default_model) do
    Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      attribute :flag, :boolean, default: -> { false }

      key_value do
        map "name", to: :name
        map "flag", to: :flag, render_default: true
      end
    end
  end

  let(:nested_model) do
    leaf = Class.new(Lutaml::Model::Serializable) do
      attribute :terms, :string, collection: true
    end
    stub_const("ConstructorDefaultsLeaf", leaf)

    Class.new(Lutaml::Model::Serializable) do
      attribute :id, :string
      attribute :data, leaf, default: -> { leaf.new }

      key_value do
        map "id", to: :id
        map "data", to: :data
      end
    end
  end

  describe "scalar and collection defaults" do
    it "tracks attributes left at their declared default in using_default?" do
      model = scalar_model.new(name: "VIM")

      expect(model.using_default?(:name)).to be(false)
      expect(model.using_default?(:count)).to be(true)
      expect(model.using_default?(:flag)).to be(true)
      expect(model.using_default?(:items)).to be(true)
      expect(model.count).to eq(5)
      expect(model.flag).to be(false)
      expect(model.items).to eq(["a"])
    end

    it "omits scalar defaults when render_default is false" do
      yaml = scalar_model.new(name: "VIM").to_yaml

      expect(yaml).to include("name: VIM")
      expect(yaml).not_to include("count:")
      expect(yaml).not_to include("flag:")
    end

    it "serializes a value passed to .new even when equal to the default" do
      model = scalar_model.new(name: "VIM", flag: false)

      expect(model.using_default?(:flag)).to be(false)
      expect(model.to_yaml).to include("flag: false")
    end

    it "serializes when render_default: true is declared on the mapping" do
      yaml = render_default_model.new(name: "VIM").to_yaml

      expect(yaml).to include("name: VIM")
      expect(yaml).to include("flag: false")
    end

    it "keeps a value the caller passed as a set value" do
      model = scalar_model.new(count: 9)

      expect(model.count).to eq(9)
      expect(model.using_default?(:count)).to be(false)
      expect(model.to_yaml).to include("count: 9")
    end

    it "clears the using-default mark when assigned after construction" do
      model = scalar_model.new(name: "VIM")
      model.flag = false

      expect(model.using_default?(:flag)).to be(false)
      expect(model.to_yaml).to include("flag: false")
    end

    it "leaves attributes without a default absent" do
      model = scalar_model.new

      expect(model.to_yaml).not_to include("name")
    end
  end

  describe "a nested-model attribute with an explicit default" do
    it "stays omission state on an untouched model" do
      model = nested_model.new

      expect(model.using_default?(:data)).to be(true)
      expect(model.to_yaml).not_to include("data")
    end

    it "serializes an in-place mutation of the default (#1272)" do
      model = nested_model.new
      model.data.terms = ["thermal-neutron"]

      expect(model.to_yaml).to include("thermal-neutron")
    end

    it "is byte-stable across a from_yaml cycle" do
      model = nested_model.new
      first = model.to_yaml

      expect(nested_model.from_yaml(first).to_yaml).to eq(first)
    end
  end

  describe "the deserialization seeds" do
    it "keeps an omitted defaulted attribute marked using-default" do
      model = scalar_model.from_yaml("{}\n")

      expect(model.count).to eq(5)
      expect(model.using_default?(:count)).to be(true)
      expect(model.to_yaml).not_to include("count:")
    end

    it "keeps a parsed value equal to the default a set value" do
      model = scalar_model.from_yaml("count: 5\n")

      expect(model.using_default?(:count)).to be(false)
      expect(model.to_yaml).to include("count: 5")
    end

    it "keeps a parsed model-valued default's omission state" do
      model = nested_model.from_yaml("id: c1\n")

      _ = model.data

      expect(model.to_yaml).not_to include("data")
    end
  end
end
