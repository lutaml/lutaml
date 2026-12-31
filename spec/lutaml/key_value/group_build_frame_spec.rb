# frozen_string_literal: true

require "spec_helper"

# lutaml#2068: the explicit-stack group build keeps its per-node state
# in GroupBuildFrame objects, and `kv_frame_step` advances them across
# nested models and absent keys. These pin the frame's shape (internal
# lane state, not a Struct) and the hydration parity around it.
class GroupBuildFrameSpecLeaf < Lutaml::Model::Serializable
  attribute :name, :string
  attribute :count, :integer
  attribute :label, :string, default: -> { "default-label" }
  attribute :tags, :string, collection: true

  key_value do
    map "name", to: :name
    map "count", to: :count
    map "label", to: :label
    map "tags", to: :tags
  end
end

class GroupBuildFrameSpecNode < Lutaml::Model::Serializable
  attribute :title, :string
  attribute :subtitle, :string
  attribute :leaf, GroupBuildFrameSpecLeaf
  attribute :leaves, GroupBuildFrameSpecLeaf, collection: true
  attribute :note, :string, default: -> { "default-note" }

  key_value do
    map "title", to: :title
    map "subtitle", to: :subtitle
    map "leaf", to: :leaf
    map "leaves", to: :leaves
    map "note", to: :note
  end
end

# Same model shape with one rule the compiled plan refuses (a custom
# deserializer), so hydration rides the interpretive per-rule walk.
class GroupBuildFrameSpecWalkNode < Lutaml::Model::Serializable
  attribute :title, :string
  attribute :subtitle, :string
  attribute :leaf, GroupBuildFrameSpecLeaf
  attribute :leaves, GroupBuildFrameSpecLeaf, collection: true
  attribute :note, :string, default: -> { "default-note" }

  key_value do
    map "title", to: :title
    map "subtitle", to: :subtitle, with: { from: :subtitle_from }
    map "leaf", to: :leaf
    map "leaves", to: :leaves
    map "note", to: :note
  end

  def subtitle_from(model, value)
    model.subtitle = value
  end
end

RSpec.describe "KV group build frames" do
  let(:frame_class) { Lutaml::KeyValue::Transform::GroupBuildFrame }
  let(:leaf_plan) do
    Lutaml::KeyValue::Transform.kv_group_plan(GroupBuildFrameSpecLeaf,
                                              :hash, :default)
  end
  let(:leaf_transform) do
    Lutaml::KeyValue::Transform.cached_transform(GroupBuildFrameSpecLeaf,
                                                 :default)
  end

  around do |example|
    lane = Lutaml::Model::Config.native_kv_lane
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      # Pin the pure-Ruby KV lanes: these examples exercise the
      # explicit-stack group build, not the native executor.
      Lutaml::Model::Config.native_kv_lane = :ruby
      example.run
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
      Lutaml::Native.clear_cached_plans!
    end
  end

  def with_native_lane
    lane = Lutaml::Model::Config.native_kv_lane
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      Lutaml::Model::Config.native_kv_lane = :auto
      Lutaml::Model::Config.native_kv_min_nodes = 0
      Lutaml::Model::Config.native_kv_min_bytes = 0
      yield
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
      Lutaml::Native.clear_cached_plans!
    end
  end

  describe "frame class" do
    it "is a plain state class, not a Struct" do
      frame = frame_class.new

      expect(frame_class < Struct).to be_nil
      expect(frame_class).not_to respond_to(:members)
      expect(frame).not_to be_a(Struct)
      expect(frame_class.instance_methods(false)).to include(:absent,
                                                              :absent=)
    end

    it "starts every member at nil for a fresh frame" do
      frame = frame_class.new

      expect(frame.absent).to be_nil
      expect(frame.children).to be_nil
      expect(frame.rows).to be_nil
      expect(frame.index).to be_nil
    end
  end

  describe "frame lifecycle through kv_frame_step" do
    it "records absent rows in an array and finalises the instance" do
      transform = leaf_transform
      plan = leaf_plan
      frame = frame_class.new.start(transform, plan, { "name" => "x" },
                                    :hash, :default, {})
      expect(transform.kv_frame_step(frame)).to eq(:done)
      result = frame.instance

      expect(frame.absent).to be_an(Array)
      expect(frame.absent.map { |row| row[0].to })
        .to eq(%i[count label tags])
      expect(result.name).to eq("x")
      expect(result.label).to eq("default-label")
      expect(result.tags).to be_nil
    end

    it "resets accumulated state when a frame is started again" do
      transform = leaf_transform
      plan = leaf_plan
      frame = frame_class.new.start(transform, plan, { "name" => "first" },
                                    :hash, :default, {})
      transform.kv_frame_step(frame)
      expect(frame.absent).not_to be_empty

      frame.start(transform, plan, { "name" => "second" },
                  :hash, :default, {})

      expect(frame.absent).to be_nil
      expect(frame.children).to be_nil
      expect(frame.instance).to be_nil
      expect(frame.index).to eq(0)
      expect(frame.slots).to eq(Array.new(plan.size,
                                          Lutaml::KeyValue::MISSING))
    end

    it "tolerates a frame with no absent rows" do
      transform = leaf_transform
      plan = leaf_plan
      doc = { "name" => "x", "count" => 2, "label" => "l",
              "tags" => %w[a b] }
      frame = frame_class.new.start(transform, plan, doc, :hash, :default, {})
      transform.kv_frame_step(frame)

      expect(frame.absent).to be_nil
      expect(frame.instance.count).to eq(2)
      expect(frame.instance.tags).to eq(%w[a b])
    end
  end

  describe "hydration parity" do
    let(:documents) do
      [
        {},
        { "title" => "only-title" },
        {
          "title" => "t",
          "subtitle" => "sub",
          "leaf" => { "name" => "solo" },
          "leaves" => [{ "name" => "a" }, { "name" => "b", "tags" => %w[x] }],
        },
        {
          "leaves" => [],
          "note" => nil,
        },
      ]
    end

    it "uses the compiled plan for the eligible model and the walk for the twin" do
      expect(leaf_plan).to be_an(Array)
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               GroupBuildFrameSpecNode, :hash, :default
             )).to be_an(Array)
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               GroupBuildFrameSpecWalkNode, :hash, :default
             )).to be(false)
    end

    it "hydrates absent keys, nested models and collections like the walk" do
      documents.each do |doc|
        grouped = GroupBuildFrameSpecNode.from_hash(doc)
        walked = GroupBuildFrameSpecWalkNode.from_hash(doc)

        expect(grouped.to_hash).to eq(walked.to_hash)
        expect(grouped.leaf&.to_hash).to eq(walked.leaf&.to_hash)
        expect(grouped.leaves&.map(&:to_hash))
          .to eq(walked.leaves&.map(&:to_hash))
      end
    end

    it "produces the same result through hash, json and yaml" do
      doc = documents[2]
      expected = GroupBuildFrameSpecNode.from_hash(doc).to_hash

      expect(GroupBuildFrameSpecNode.from_json(doc.to_json).to_hash)
        .to eq(expected)
      expect(GroupBuildFrameSpecNode.from_yaml(doc.to_yaml).to_hash)
        .to eq(expected)
    end

    it "matches the native KV lane when the extension is available" do
      skip "lutaml_rs extension is not available" unless
        Lutaml::Native.plan_path_compatible?

      doc = documents[2]
      ruby_lane = GroupBuildFrameSpecNode.from_hash(doc).to_hash
      native_lane = with_native_lane do
        GroupBuildFrameSpecNode.from_hash(doc).to_hash
      end

      expect(native_lane).to eq(ruby_lane)
    end

    it "stays stable across repeated hydration with GC and compaction" do
      doc = documents[2]
      expected = GroupBuildFrameSpecNode.from_hash(doc).to_hash

      20.times do |round|
        GC.start if (round % 5).zero?
        GC.compact if (round % 10).zero? && GC.respond_to?(:compact)

        expect(GroupBuildFrameSpecNode.from_hash(doc).to_hash).to eq(expected)
      end
    end
  end
end
