# frozen_string_literal: true

require "spec_helper"
require "lutaml/store"

module DeltaPutSpec
  class Leaf < Lutaml::Model::Serializable
    attribute :value, :string
    attribute :score, :integer
    attribute :tags, :string, collection: true

    key_value do
      map "value", to: :value
      map "score", to: :score
      map "tags", to: :tags
    end
  end

  class Doc < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :note, :string
    attribute :status, :string, default: -> { "draft" }
    attribute :meta, Leaf
    attribute :entries, Leaf, collection: true

    key_value do
      map "id", to: :id
      map "note", to: :note
      map "status", to: :status
      map "meta", to: :meta
      map "entries", to: :entries
    end

    xml do
      element "doc"
      map_element "id", to: :id
      map_element "entries", to: :entries
    end
  end

  class Branch < Lutaml::Model::Serializable
    attribute :lead, Leaf
    attribute :leaves, Leaf, collection: true

    key_value do
      map "lead", to: :lead
      map "leaves", to: :leaves
    end
  end

  class Tree < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :branches, Branch, collection: true

    key_value do
      map "name", to: :name
      map "branches", to: :branches
    end
  end

  class Defaults < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :settings, :hash, default: -> { {} }

    key_value do
      map "name", to: :name
      map "settings", to: :settings
    end
  end

  class CustomMethod < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map "name", to: :name, with: { to: :render_name }
    end

    def render_name(model, doc)
      doc["name"] = model.name
    end
  end

  class CachedDoc < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :entries, Leaf, collection: true

    cache_conversions

    key_value do
      map "id", to: :id
      map "entries", to: :entries
    end
  end

  class Node < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :child, Node

    key_value do
      map "name", to: :name
      map "child", to: :child
    end
  end

  module_function

  def sample_doc
    Doc.new(
      id: "d1",
      meta: Leaf.new(value: "meta", score: 1, tags: ["a"]),
      entries: [
        Leaf.new(value: "v1", score: 10, tags: ["x"]),
        Leaf.new(value: "v2", score: 20, tags: ["y"]),
      ],
    )
  end
end

RSpec.describe "Incremental projection (delta put)" do
  let(:doc) { DeltaPutSpec.sample_doc }

  after do
    Lutaml::Model::Config.conversion_cache = nil
  end

  describe "dirty-set tracking" do
    it "does not allocate tracking state before a full render" do
      instance = DeltaPutSpec::Doc.new(id: "a")

      expect(instance.lutaml_dirty?).to be(false)
      expect(instance.lutaml_dirty_entries).to eq([])
      expect(instance.__lutaml_delta_armed?).to be(false)
    end

    it "records scalar writes and clears them on a full render" do
      prev = doc.to_hash
      expect(prev["id"]).to eq("d1")
      expect(doc.lutaml_dirty?).to be(false)

      doc.id = "d2"

      expect(doc.lutaml_dirty?).to be(true)
      expect(doc.lutaml_dirty_entries).to include([:id, :value, nil])
      expect(doc.dirty_attributes).to eq([:id])
      expect(doc.using_default?(:id)).to be(false)

      doc.to_hash

      expect(doc.lutaml_dirty?).to be(false)
      expect(doc.lutaml_dirty_entries).to be_empty
    end

    it "tracks nested singular mutations up the owner chain" do
      doc.to_hash
      doc.meta.score = 42

      expect(doc.meta.lutaml_dirty_entries).to include([:score, :value, nil])
      expect(doc.lutaml_dirty_entries).to include([:meta, :child, nil])
      expect(doc.dirty_attributes).to eq([:meta])
    end

    it "tracks collection item mutations with the item index" do
      doc.to_hash
      doc.entries[1].value = "changed"

      expect(doc.entries[1].lutaml_dirty_entries).to include(
        [:value, :value, nil],
      )
      expect(doc.lutaml_dirty_entries).to include([:entries, :item, 1])
    end

    it "tracks in-place collection mutations at the attribute" do
      doc.to_hash
      doc.entries << DeltaPutSpec::Leaf.new(value: "added")

      expect(doc.lutaml_dirty_entries).to include([:entries, :value, nil])

      doc.to_hash
      doc.entries[0].tags << "extra"

      expect(doc.entries[0].lutaml_dirty_entries).to include(
        [:tags, :value, nil],
      )
      expect(doc.lutaml_dirty_entries).to include([:entries, :item, 0])
    end

    it "tracks mutable default hash writes" do
      instance = DeltaPutSpec::Defaults.new(name: "x")
      previous = instance.to_hash

      instance.settings["theme"] = "dark"

      expect(instance.lutaml_dirty?).to be(true)
      expect(instance.lutaml_dirty_entries).to include(
        [:settings, :value, nil],
      )
      expect(DeltaPutSpec::Defaults.delta_put(previous, instance))
        .to eq(instance.to_hash)
    end

    it "preserves using_default? semantics across renders" do
      doc.to_hash
      expect(doc.using_default?(:status)).to be(true)

      doc.status = "published"
      doc.to_hash

      expect(doc.using_default?(:status)).to be(false)
    end

    it "serializes a frozen instance and a graph with frozen children" do
      frozen_root = DeltaPutSpec.sample_doc.freeze
      expect(frozen_root.to_hash["id"]).to eq("d1")

      graph = DeltaPutSpec.sample_doc
      graph.meta.freeze
      expect(graph.to_hash["meta"]["value"]).to eq("meta")
    end

    it "hashes a frozen instance to build a new model from it" do
      frozen = DeltaPutSpec::Leaf.new(value: "base", score: 1).freeze
      offsets = frozen.to_hash.transform_keys(&:to_sym)

      built = DeltaPutSpec::Leaf.new(**offsets, score: 2)

      expect(built.score).to eq(2)
    end
  end

  describe "delta parity" do
    it "splices a scalar edit into the previous hash document" do
      previous = doc.to_hash
      previous_snapshot = Marshal.load(Marshal.dump(previous))
      doc.id = "d2"

      updated = DeltaPutSpec::Doc.delta_put(previous, doc)
      full = doc.to_hash

      expect(updated).to eq(full)
      expect(updated).not_to be(previous)
      expect(previous).to eq(previous_snapshot)

      doc.id = "d3"
      expect(doc.delta_put(full)).to eq(doc.to_hash)
    end

    it "matches one full put after N accumulated edits" do
      previous = doc.to_hash

      doc.id = "d9"
      doc.note = "inserted"
      doc.status = "published"
      doc.meta.value = "meta-changed"
      doc.meta.tags << "b"
      doc.entries[0].score = 99
      doc.entries[1].tags << "z"
      doc.entries << DeltaPutSpec::Leaf.new(value: "v3", score: 30)
      doc.entries.pop
      doc.entries[0] = DeltaPutSpec::Leaf.new(value: "replacement")
      doc.note = nil

      updated = DeltaPutSpec::Doc.delta_put(previous, doc)

      expect(updated).to eq(doc.to_hash)
      expect(updated.keys).to eq(doc.to_hash.keys)
    end

    it "chains delta puts across successive edits" do
      document = doc.to_hash
      edits = [
        -> { doc.id = "e1" },
        -> { doc.meta.score = 5 },
        -> { doc.entries[1].value = "e2" },
        -> { doc.entries << DeltaPutSpec::Leaf.new(value: "e3") },
        -> { doc.entries[0].tags << "t" },
      ]

      edits.each do |edit|
        edit.call
        document = DeltaPutSpec::Doc.delta_put(document, doc)
      end

      expect(document).to eq(doc.to_hash)
    end

    it "splices deep singular and collection mutations" do
      tree = DeltaPutSpec::Tree.new(
        name: "root",
        branches: [
          DeltaPutSpec::Branch.new(
            lead: DeltaPutSpec::Leaf.new(value: "l1"),
            leaves: [
              DeltaPutSpec::Leaf.new(value: "a", score: 1),
              DeltaPutSpec::Leaf.new(value: "b", score: 2),
            ],
          ),
          DeltaPutSpec::Branch.new(
            lead: DeltaPutSpec::Leaf.new(value: "l2"),
          ),
        ],
      )

      previous = tree.to_hash
      tree.branches[0].leaves[1].value = "changed"
      tree.branches[1].lead.score = 7

      updated = DeltaPutSpec::Tree.delta_put(previous, tree)

      expect(updated).to eq(tree.to_hash)
      expect(previous["branches"][0]["leaves"][1]["value"]).to eq("b")
    end

    it "inserts and removes keys in full-emission order" do
      previous = doc.to_hash
      expect(previous).not_to have_key("note")

      doc.note = "new key"
      inserted = DeltaPutSpec::Doc.delta_put(previous, doc)
      expect(inserted).to eq(doc.to_hash)
      expect(inserted.keys).to eq(doc.to_hash.keys)

      baseline = doc.to_hash
      doc.note = nil
      removed = DeltaPutSpec::Doc.delta_put(baseline, doc)
      expect(removed).to eq(doc.to_hash)
      expect(removed).not_to have_key("note")
    end

    it "falls back to a full emission for collection structural changes" do
      previous = doc.to_hash

      doc.entries.pop
      removed = DeltaPutSpec::Doc.delta_put(previous, doc)
      expect(removed).to eq(doc.to_hash)

      doc.entries << DeltaPutSpec::Leaf.new(value: "new")
      added = DeltaPutSpec::Doc.delta_put(previous, doc)
      expect(added).to eq(doc.to_hash)
    end

    it "honors only/except render options" do
      previous = DeltaPutSpec::Doc.as_hash(doc, only: [:id])
      doc.id = "filtered"

      updated = DeltaPutSpec::Doc.delta_put(
        previous, doc, format: :hash, only: [:id]
      )

      expect(updated).to eq(DeltaPutSpec::Doc.as_hash(doc, only: [:id]))
    end

    it "parity across JSON, YAML, TOML and Hash string documents" do
      %i[json yaml toml].each do |format|
        instance = DeltaPutSpec.sample_doc
        previous = instance.public_send(:"to_#{format}")

        instance.id = "changed"
        instance.meta.value = "meta2"
        instance.entries[1].score = 77
        instance.entries << DeltaPutSpec::Leaf.new(value: "added")

        updated = DeltaPutSpec::Doc.delta_put(
          previous, instance, format: format
        )

        expect(updated).to eq(instance.public_send(:"to_#{format}"))
      end
    end

    it "accepts a parsed Hash with an explicit format" do
      instance = DeltaPutSpec.sample_doc
      previous_tree = instance.to_hash
      instance.id = "changed"
      instance.entries[0].value = "changed"

      updated = DeltaPutSpec::Doc.delta_put(
        previous_tree, instance, format: :json
      )

      expect(updated).to eq(instance.to_hash)
    end

    it "preserves pretty JSON options when re-serializing" do
      instance = DeltaPutSpec.sample_doc
      previous = instance.to_json(pretty: true)
      instance.id = "pretty"

      updated = DeltaPutSpec::Doc.delta_put(
        previous, instance, format: :json, pretty: true
      )

      expect(updated).to eq(instance.to_json(pretty: true))
    end

    it "exposes Transformation#emit_delta" do
      instance = DeltaPutSpec.sample_doc
      transformation = DeltaPutSpec::Doc.transformation_for(:hash)
      previous = transformation.transform(instance)
      instance.id = "transformed"

      updated = transformation.emit_delta(previous, instance)

      expect(updated).to eq(transformation.transform(instance))
    end

    it "works with a delta snapshot" do
      instance = DeltaPutSpec.sample_doc
      snapshot = instance.delta_snapshot(format: :json)
      instance.id = "snapshotted"

      updated = DeltaPutSpec::Doc.delta_put(snapshot, instance)

      expect(updated).to eq(instance.to_json)
    end

    it "falls back to a full document when the instance is not armed" do
      instance = DeltaPutSpec.sample_doc
      previous = { "id" => "d1" }
      instance.id = "unarmed"

      expect(DeltaPutSpec::Doc.delta_put(previous, instance))
        .to eq(instance.to_hash)
      expect(instance.lutaml_dirty?).to be(false)
    end

    it "handles deep chains without growing the VM stack" do
      node = DeltaPutSpec::Node.new(name: "leaf")
      3_000.times { node = DeltaPutSpec::Node.new(name: "n", child: node) }
      previous = node.to_hash
      leaf = node
      leaf = leaf.child while leaf.child
      leaf.name = "changed"

      updated = DeltaPutSpec::Node.delta_put(previous, node)
      expected = node.to_hash

      # Walk both deep trees iteratively: deep Hash equality comparison
      # itself recurses and overflows the Windows VM stack.
      actual = updated
      while expected["child"]
        expect(actual["name"]).to eq(expected["name"])
        expect(actual["child"]).not_to be_nil
        actual = actual["child"]
        expected = expected["child"]
      end
      expect(actual["name"]).to eq(expected["name"])
    end
  end

  describe "opt-outs and fallbacks" do
    it "raises an explicit DeltaUnsupportedError for XML" do
      previous = doc.to_hash
      doc.id = "xml"

      expect do
        DeltaPutSpec::Doc.delta_put(previous, doc, format: :xml)
      end.to raise_error(Lutaml::Model::DeltaUnsupportedError) do |error|
        expect(error.format).to eq(:xml)
        expect(error.clause).to eq(:xml_lane_not_compiled_for_delta)
        expect(error.message).to include("xml_lane_not_compiled_for_delta")
      end

      expect(
        Lutaml::Model::Delta.opt_out_stats[:xml_lane_not_compiled_for_delta],
      ).to be >= 1
    end

    it "reports the key-value compiled formats as supported" do
      expect(DeltaPutSpec::Doc.delta_supported?(:hash)).to be(true)
      expect(DeltaPutSpec::Doc.delta_supported?(:json)).to be(true)
      expect(DeltaPutSpec::Doc.delta_supported?(:yaml)).to be(true)
      expect(DeltaPutSpec::Doc.delta_supported?(:toml)).to be(true)
      expect(DeltaPutSpec::Doc.delta_supported?(:xml)).to be(false)
    end

    it "falls back to full emission with a named clause for custom methods" do
      instance = DeltaPutSpec::CustomMethod.new(name: "a")
      previous = instance.to_hash
      instance.name = "b"

      updated = DeltaPutSpec::CustomMethod.delta_put(previous, instance)

      expect(updated).to eq(instance.to_hash)
      expect(Lutaml::Model::Delta.opt_out_stats[:custom_method]).to be >= 1
    end

    it "exposes the base Transformation delta opt-out" do
      transformation = DeltaPutSpec::Doc.transformation_for(:xml)

      expect(transformation.delta_supported?).to be(false)
      expect do
        transformation.emit_delta({}, doc)
      end.to raise_error(Lutaml::Model::DeltaUnsupportedError)
    end
  end

  describe "conversion caching interaction" do
    let(:store) do
      Lutaml::Store::BasicStore.new(adapter: { type: :memory })
    end

    before do
      Lutaml::Model::Config.conversion_cache = store
    end

    it "keeps the cache key stable across renders and clears dirty state" do
      instance = DeltaPutSpec::CachedDoc.new(
        id: "c1",
        entries: [DeltaPutSpec::Leaf.new(value: "1")],
      )

      first = instance.to_json
      expect(store.size).to eq(1)
      expect(instance.lutaml_dirty?).to be(false)
      expect(instance.to_json).to eq(first)
      expect(store.size).to eq(1)

      instance.entries[0].value = "2"
      second = instance.to_json

      expect(second).to include("2")
      expect(store.size).to eq(2)
      expect(instance.to_json).to eq(second)
      expect(store.size).to eq(2)
      expect(instance.lutaml_dirty?).to be(false)
    end

    it "invalidates a delta baseline when caches are cleared" do
      instance = DeltaPutSpec::CachedDoc.new(
        id: "c1",
        entries: [DeltaPutSpec::Leaf.new(value: "1")],
      )
      previous = instance.to_json
      instance.id = "c2"

      Lutaml::Model::GlobalContext.clear_caches
      updated = DeltaPutSpec::CachedDoc.delta_put(
        previous, instance, format: :json
      )

      expect(updated).to eq(instance.to_json)
      expect(
        Lutaml::Model::Delta.opt_out_stats[:delta_baseline_invalidated],
      ).to be >= 1
    end

    it "invalidates a delta baseline when the cache store is replaced" do
      instance = DeltaPutSpec::CachedDoc.new(
        id: "c1",
        entries: [DeltaPutSpec::Leaf.new(value: "1")],
      )
      previous = instance.to_json
      instance.id = "c2"

      Lutaml::Model::Config.conversion_cache =
        Lutaml::Store::BasicStore.new(adapter: { type: :memory })
      updated = DeltaPutSpec::CachedDoc.delta_put(
        previous, instance, format: :json
      )

      expect(updated).to eq(instance.to_json)
      expect(
        Lutaml::Model::Delta.opt_out_stats[:delta_baseline_invalidated],
      ).to be >= 1
    end
  end

  describe "incremental cost" do
    it "emits a leaf edit with materially fewer allocations than a full put" do
      instance = DeltaPutSpec::Doc.new(
        id: "large",
        entries: Array.new(2_000) do |index|
          DeltaPutSpec::Leaf.new(
            value: "v#{index}",
            score: index,
            tags: ["t#{index % 10}"],
          )
        end,
      )
      previous = instance.to_hash
      instance.entries[1_000].score = -1
      warm = DeltaPutSpec::Doc.delta_put(previous, instance)
      expect(warm).to eq(DeltaPutSpec::Doc.as_hash(instance))

      previous = instance.to_hash
      instance.entries[1_000].score = -2
      GC.start
      before_delta = GC.stat[:total_allocated_objects]
      delta_document = DeltaPutSpec::Doc.delta_put(previous, instance)
      delta_allocations =
        GC.stat[:total_allocated_objects] - before_delta
      expect(delta_document).to eq(instance.to_hash)

      instance.entries[1_000].score = -3
      GC.start
      before_full = GC.stat[:total_allocated_objects]
      full_document = instance.to_hash
      full_allocations = GC.stat[:total_allocated_objects] - before_full

      expect(full_document["entries"].size).to eq(2_000)
      expect(delta_allocations).to be < full_allocations * 0.05
    end
  end
end
