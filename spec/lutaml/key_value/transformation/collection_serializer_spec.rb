# frozen_string_literal: true

require "spec_helper"

RSpec.describe Lutaml::KeyValue::Transformation::CollectionSerializer do
  let(:format) { :json }
  let(:register_id) { :default }

  let(:transformation_factory) do
    lambda do |_type_class|
      raise "unexpected nested model transformation in collection_serializer_spec"
    end
  end

  let(:value_serializer) do
    Lutaml::KeyValue::Transformation::ValueSerializer.new(
      format: format,
      register_id: register_id,
      transformation_factory: transformation_factory,
    )
  end

  let(:serializer) do
    described_class.new(
      format: format,
      register_id: register_id,
      value_serializer: value_serializer,
      transformation_factory: transformation_factory,
    )
  end

  describe "#initialize" do
    it "stores format" do
      expect(serializer.format).to eq(:json)
    end

    it "stores register_id" do
      expect(serializer.register_id).to eq(:default)
    end

    it "stores value_serializer" do
      expect(serializer.value_serializer).to eq(value_serializer)
    end

    it "stores transformation_factory" do
      expect(serializer.transformation_factory).to eq(transformation_factory)
    end
  end

  describe "#keyed_collection_key_attribute" do
    it "returns nil for nil child_mappings" do
      expect(serializer.keyed_collection_key_attribute(nil)).to be_nil
    end

    it "returns the key attribute when present" do
      child_mappings = { id: :key, name: :value }
      expect(serializer.keyed_collection_key_attribute(child_mappings)).to eq(:id)
    end

    it "returns nil when no :key mapping" do
      child_mappings = { name: :value }
      expect(serializer.keyed_collection_key_attribute(child_mappings)).to be_nil
    end
  end

  describe "#serialize" do
    let(:parent) { Lutaml::KeyValue::DataModel::Element.new("root") }
    let(:rule) { build_rule(is_collection: true) }

    context "with nil collection" do
      it "skips nil collection by default" do
        rule = build_rule(is_collection: true, value_map: { to: { nil: :omit } })
        serializer.serialize(parent, nil, rule)
        expect(parent.children).to be_empty
      end

      it "renders nil when value_map says nil → :nil" do
        rule = build_rule(is_collection: true, value_map: { to: { nil: :nil } })
        serializer.serialize(parent, nil, rule)
        expect(parent.children).not_to be_empty
        expect(parent.children.first.value).to be_nil
      end

      it "renders empty array when value_map says nil → :empty" do
        rule = build_rule(is_collection: true, value_map: { to: { nil: :empty } })
        serializer.serialize(parent, nil, rule)
        expect(parent.children).not_to be_empty
        expect(parent.children.first.value).to eq([])
      end
    end

    context "with empty collection" do
      it "creates element with empty array" do
        serializer.serialize(parent, [], rule)
        expect(parent.children).not_to be_empty
        expect(parent.children.first.value).to eq([])
      end
    end

    context "with array collection" do
      it "creates element with children for each item" do
        serializer.serialize(parent, ["item1", "item2"], rule)
        expect(parent.children).not_to be_empty
        expect(parent.children.first.value).to eq(["item1", "item2"])
      end
    end

    context "with keyed collection" do
      let(:rule) do
        build_rule(is_collection: true,
                   collection_info: { child_mappings: { id: :key } })
      end

      it "creates keyed hash element" do
        item_class = Class.new do
          attr_accessor :id, :name

          def initialize(id, name)
            @id = id
            @name = name
          end
        end

        items = [item_class.new("key1", "value1"),
                 item_class.new("key2", "value2")]
        serializer.serialize(parent, items, rule)
        expect(parent.children).not_to be_empty
        expect(parent.children.first.value).to be_a(Hash)
      end
    end
  end

  describe "#serialize_array" do
    let(:parent) { Lutaml::KeyValue::DataModel::Element.new("root") }
    let(:rule) { build_rule(serialized_name: "items") }

    it "creates element with empty array for empty items" do
      serializer.serialize_array(parent, [], rule, {})
      expect(parent.children.first.value).to eq([])
    end

    it "creates element with children for each item" do
      serializer.serialize_array(parent, ["item1", "item2"], rule, {})
      expect(parent.children).not_to be_empty
      expect(parent.children.first.value).to eq(["item1", "item2"])
    end
  end

  describe "#serialize_keyed" do
    let(:parent) { Lutaml::KeyValue::DataModel::Element.new("root") }
    let(:rule) { build_rule(serialized_name: "items") }
    let(:key_attribute) { :id }
    let(:child_mappings) { { id: :key } }

    it "creates keyed hash element" do
      item_class = Class.new do
        attr_accessor :id, :name

        def initialize(id, name)
          @id = id
          @name = name
        end
      end

      items = [item_class.new("key1", "value1")]
      serializer.serialize_keyed(parent, items, rule, key_attribute,
                                 child_mappings, {})
      expect(parent.children).not_to be_empty
      expect(parent.children.first.value).to be_a(Hash)
    end
  end

  describe "RenderPolicy integration" do
    it "includes RenderPolicy module" do
      expect(serializer.class.ancestors).to include(Lutaml::Model::RenderPolicy)
    end

    it "includes should_skip_value? method" do
      expect(serializer.methods).to include(:should_skip_value?)
    end
  end

  # Helper method to build a real CompiledRule
  def build_rule(attribute_type: nil, attribute_name: :test, serialized_name: "test",
                 is_collection: false, collection_info: nil, child_transformation: nil,
                 **options)
    collection_info ||= {} if is_collection
    Lutaml::Model::CompiledRule.new(
      attribute_name: attribute_name,
      serialized_name: serialized_name,
      attribute_type: attribute_type,
      collection_info: collection_info,
      child_transformation: child_transformation,
      **options,
    )
  end
end
