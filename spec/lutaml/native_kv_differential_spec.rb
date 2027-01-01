# frozen_string_literal: true

require "spec_helper"

# lutaml#1991: the interpretive (Ruby) key-value lane and the fused native
# lane must render the same document the same way. Any lane-specific rule
# (render_default, render_nil, render_empty, nested collections of
# associated models, polymorphic maps) that drifts shows up here as a
# byte difference between the two lanes — the class of defect that shipped
# as lutaml#1972 (the fused emitter dropped render_default defaults).
module NativeKvDifferentialSpec
  class DefaultChild < Lutaml::Model::Serializable
    attribute :kind, :string, default: "label"
    attribute :text, :string

    json do
      map "kind", to: :kind, render_default: true
      map "text", to: :text
    end
  end

  class DefaultParent < Lutaml::Model::Serializable
    attribute :dim, :string, default: "0.1"
    attribute :notation, :string
    attribute :child, DefaultChild
    attribute :children, DefaultChild, collection: true, default: -> { [] }

    json do
      map "dim", to: :dim, render_default: true
      map "notation", to: :notation
      map "child", to: :child
      map "children", to: :children
    end
  end

  class PolicyModel < Lutaml::Model::Serializable
    attribute :as_nil, :string
    attribute :as_empty, :string
    attribute :plain, :string
    attribute :empties, :string, collection: true, default: -> { [] }
    attribute :defaulted, :string, default: "d"

    json do
      map "asNil", to: :as_nil, render_nil: true
      map "asEmpty", to: :as_empty, render_nil: :as_empty
      map "plain", to: :plain
      map "empties", to: :empties, render_empty: true
      map "defaulted", to: :defaulted, render_default: true
    end
  end

  class ProcDefault < Lutaml::Model::Serializable
    attribute :flag, :boolean, default: -> { false }
    attribute :count, :integer, default: -> { 0 }
    attribute :label, :string

    key_value do
      map "flag", to: :flag
      map "count", to: :count
      map "label", to: :label
    end
  end

  class Leaf < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :count, :integer

    json do
      map "label", to: :label
      map "count", to: :count
    end
  end

  class Tree < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaf, Leaf
    attribute :leaves, Leaf, collection: true, default: -> { [] }

    json do
      map "name", to: :name
      map "leaf", to: :leaf
      map "leaves", to: :leaves
    end
  end

  # Both formats define the same wire names and render policies, so the
  # Hash rendering of the document equals its JSON rendering.
  class BothFormats < Lutaml::Model::Serializable
    attribute :code, :string, default: "X"
    attribute :note, :string
    attribute :tags, :string, collection: true, default: -> { [] }

    json do
      map "code", to: :code, render_default: true
      map "note", to: :note, render_nil: true
      map "tags", to: :tags, render_empty: true
    end

    hsh do
      map "code", to: :code, render_default: true
      map "note", to: :note, render_nil: true
      map "tags", to: :tags, render_empty: true
    end
  end

  class PolySource < Lutaml::Model::Serializable
    attribute :kind, :string
    attribute :label, :string

    json do
      map "kind", to: :kind
      map "label", to: :label
    end
  end

  class PolyMac < PolySource
    attribute :arch, :string

    json do
      map "arch", to: :arch
    end
  end

  class PolyWin < PolySource
    attribute :edition, :string

    json do
      map "edition", to: :edition
    end
  end

  class PolyDoc < Lutaml::Model::Serializable
    attribute :source, PolySource
    attribute :sources, PolySource, collection: true, default: -> { [] }

    json do
      map "source", to: :source, polymorphic: {
        attribute: "kind",
        class_map: {
          "mac" => "NativeKvDifferentialSpec::PolyMac",
          "win" => "NativeKvDifferentialSpec::PolyWin",
        },
      }
      map "sources", to: :sources, polymorphic: {
        attribute: "kind",
        class_map: {
          "mac" => "NativeKvDifferentialSpec::PolyMac",
          "win" => "NativeKvDifferentialSpec::PolyWin",
        },
      }
    end
  end

  # Class-level discriminator (`polymorphic_map:`) on a model row.
  class PolyMapBase < Lutaml::Model::Serializable
    attribute :_class, :string, polymorphic_class: true
    attribute :name, :string

    key_value do
      map "_class", to: :_class, polymorphic_map: {
        "NativeKvDifferentialSpec::PolyMapCircle" => "NativeKvDifferentialSpec::PolyMapCircle",
        "NativeKvDifferentialSpec::PolyMapSquare" => "NativeKvDifferentialSpec::PolyMapSquare",
        "NativeKvDifferentialSpec::PolyMapBase" => "NativeKvDifferentialSpec::PolyMapBase",
      }
      map "name", to: :name
    end
  end

  class PolyMapCircle < PolyMapBase
    attribute :radius, :integer

    key_value do
      map "_class", to: :_class
      map "name", to: :name
      map "radius", to: :radius
    end
  end

  class PolyMapSquare < PolyMapBase
    attribute :side, :integer

    key_value do
      map "_class", to: :_class
      map "name", to: :name
      map "side", to: :side
    end
  end

  class PolyMapDoc < Lutaml::Model::Serializable
    attribute :shape, PolyMapBase
    attribute :shapes, PolyMapBase, collection: true

    key_value do
      map "shape", to: :shape
      map "shapes", to: :shapes
    end
  end

  # Root mapping shapes (#144): the whole document is the keyed map,
  # executed natively through the plan's root child_map row.
  class RootEntry < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer

    key_value do
      map "name", to: :name
      map "count", to: :count
    end
  end

  class RootKeyOnly < Lutaml::Model::Serializable
    attribute :entries, RootEntry, collection: true

    key_value do
      map to: :entries, root_mappings: { name: :key }
    end
  end

  class RootDetail < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :note, :string

    key_value do
      map "label", to: :label
      map "note", to: :note
    end
  end

  class RootComplexEntry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :kind, :string
    attribute :detail, RootDetail
    attribute :unmapped_extra, :string

    key_value do
      map "id", to: :id
      map "kind", to: :kind
      map "detail", to: :detail
      map "extra", to: :unmapped_extra
    end
  end

  class RootComplex < Lutaml::Model::Serializable
    attribute :entries, RootComplexEntry, collection: true

    key_value do
      map to: :entries, root_mappings: {
        id: :key,
        kind: :type,
        detail: :value,
      }
    end
  end

  class RootPathEntry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :count, :integer
    attribute :note, :string
    attribute :detail, RootDetail

    key_value do
      map "id", to: :id
      map "count", to: :count
      map "note", to: :note
      map "detail", to: :detail
    end
  end

  class RootPathCollection < Lutaml::Model::Serializable
    attribute :entries, RootPathEntry, collection: true

    key_value do
      map to: :entries, root_mappings: {
        id: :key,
        count: ["meta", "count"],
        note: ["meta", "note"],
        detail: "details",
      }
    end
  end

  class RootScalarEntry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :count, :integer

    key_value do
      map "id", to: :id
      map "count", to: :count
    end
  end

  class RootScalarValue < Lutaml::Model::Serializable
    attribute :entries, RootScalarEntry, collection: true

    key_value do
      map to: :entries, root_mappings: { id: :key, count: :value }
    end
  end

  class RootMixed < Lutaml::Model::Serializable
    attribute :entries, RootEntry, collection: true
    attribute :extras, :hash

    key_value do
      map to: :entries, root_mappings: { name: :key }
      map_unmapped to: :extras
    end
  end

  class RootKeyModelEntry < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer
    attribute :detail, RootDetail

    key_value do
      map "name", to: :name
      map "count", to: :count
      map "detail", to: :detail
    end
  end

  class RootKeyModel < Lutaml::Model::Serializable
    attribute :entries, RootKeyModelEntry, collection: true

    key_value do
      map to: :entries, root_mappings: { name: :key }
    end
  end

  def self.attributes_state(model)
    model.class.attributes(model.lutaml_register).keys.to_h do |name|
      [name, [model.public_send(name), model.using_default?(name)]]
    end
  end

  CASES = [
    ["render_default defaults", DefaultParent,
     lambda {
       DefaultParent.new(notation: "xsd",
                         child: DefaultChild.new(text: "hello"))
     }],
    ["render_default all set", DefaultParent,
     lambda {
       DefaultParent.new(
         dim: "0.2", notation: "xsd",
         child: DefaultChild.new(kind: "tag", text: "hi"),
         children: [DefaultChild.new(text: "a"),
                    DefaultChild.new(kind: "k", text: "b")]
       )
     }],
    ["render policies unset", PolicyModel, lambda { PolicyModel.new }],
    ["render policies set", PolicyModel,
     lambda {
       PolicyModel.new(as_nil: "n", as_empty: "", plain: "p",
                       empties: ["x"])
     }],
    ["nested collections empty", Tree,
     lambda { Tree.new(name: "t", leaf: Leaf.new(label: "l")) }],
    ["nested collections full", Tree,
     lambda {
       Tree.new(name: "t", leaf: Leaf.new(label: "l", count: 2),
                leaves: [Leaf.new(label: "a"),
                         Leaf.new(label: "b", count: 1)])
     }],
    ["both formats default", BothFormats, lambda { BothFormats.new }],
    ["both formats set", BothFormats,
     lambda { BothFormats.new(note: "n", tags: ["t1"]) }],
    ["polymorphic document", PolyDoc,
     lambda {
       PolyDoc.new(
         source: PolyMac.new(kind: "mac", label: "m", arch: "arm64"),
         sources: [PolyWin.new(kind: "win", label: "w", edition: "11")],
       )
     }],
    ["class-level polymorphic map", PolyMapDoc,
     lambda {
       PolyMapDoc.new(
         shape: PolyMapCircle.new(_class: "NativeKvDifferentialSpec::PolyMapCircle",
                                  name: "c", radius: 2),
         shapes: [
           PolyMapSquare.new(_class: "NativeKvDifferentialSpec::PolyMapSquare",
                             name: "s", side: 3),
           PolyMapBase.new(_class: "NativeKvDifferentialSpec::PolyMapBase",
                           name: "bare"),
         ],
       )
     }],
    ["root mapping key-only", RootKeyOnly,
     lambda {
       RootKeyOnly.new(
         entries: [RootEntry.new(name: "a", count: 1),
                   RootEntry.new(name: "b")],
       )
     }],
    ["root mapping key and value", RootComplex,
     lambda {
       RootComplex.new(
         entries: [
           RootComplexEntry.new(
             id: "one", kind: "k1",
             detail: RootDetail.new(label: "L", note: "N"),
             unmapped_extra: "ignored"
           ),
           RootComplexEntry.new(id: "two", detail: RootDetail.new(label: "M")),
         ],
       )
     }],
    ["root mapping paths and model detail", RootPathCollection,
     lambda {
       RootPathCollection.new(
         entries: [
           RootPathEntry.new(
             id: "p1", count: 7, note: "N",
             detail: RootDetail.new(label: "L", note: "N")
           ),
           RootPathEntry.new(id: "p2"),
         ],
       )
     }],
    ["root mapping direct scalar value", RootScalarValue,
     lambda {
       RootScalarValue.new(
         entries: [
           RootScalarEntry.new(id: "s1", count: 7),
           RootScalarEntry.new(id: "s2"),
         ],
       )
     }],
    ["root mapping with map_unmapped falls back", RootMixed,
     lambda {
       RootMixed.new(
         entries: [RootEntry.new(name: "m1", count: 2)],
         extras: { "outside" => "kept" },
       )
     }],
    ["root mapping key-only with model detail", RootKeyModel,
     lambda {
       RootKeyModel.new(
         entries: [
           RootKeyModelEntry.new(
             name: "m1", count: 3,
             detail: RootDetail.new(label: "L")
           ),
           RootKeyModelEntry.new(name: "m2"),
         ],
       )
     }],
    ["root mapping empty collection", RootKeyOnly,
     lambda { RootKeyOnly.new(entries: []) }],
  ].freeze
end

RSpec.describe "Native KV differential corpus" do
  around do |example|
    lane = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      example.run
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
      Lutaml::Native.clear_cached_plans!
    end
  end

  before do
    skip "lutaml_rs extension is not available" unless
      Lutaml::Native.plan_path_compatible?
  end

  def use_lane(lane)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = false
    Lutaml::Model::Config.native_kv_min_nodes = 0
    Lutaml::Model::Config.native_kv_min_bytes = 0
    yield
  end

  def render_in(lane, instance)
    use_lane(lane) do
      { json: instance.to_json, hash: instance.to_hash }
    end
  end

  def hydrate_in(lane, model_class, json)
    use_lane(lane) { model_class.from_json(json) }
  end

  NativeKvDifferentialSpec::CASES.each do |label, model_class, build|
    it "renders #{label} identically on the interpretive and fused lanes" do
      instance = build.call
      ruby = render_in(:ruby, instance)
      auto = render_in(:auto, instance)

      expect(auto[:json]).to eq(ruby[:json]),
                              "JSON drift for #{label}:\n" \
                              "ruby: #{ruby[:json]}\nauto: #{auto[:json]}"
      expect(auto[:hash]).to eq(ruby[:hash]), "Hash drift for #{label}"

      plan = Lutaml::Native.plan_for(model_class, :json, :default)
      if plan.is_a?(Lutaml::Native::PlanEntry) && plan.emit_fusible
        fused = use_lane(:auto) do
          Lutaml::Native.emit_json_source(model_class, :default, instance, {})
        end
        expect(fused).to eq(ruby[:json]),
                        "fused lane drift for #{label}:\n" \
                        "ruby:  #{ruby[:json]}\nfused: #{fused.inspect}"
      end

      ruby_model = hydrate_in(:ruby, model_class, ruby[:json])
      auto_model = hydrate_in(:auto, model_class, ruby[:json])
      expect(NativeKvDifferentialSpec.attributes_state(auto_model))
        .to eq(NativeKvDifferentialSpec.attributes_state(ruby_model)),
            "hydration drift for #{label}"
      expect(render_in(:auto, auto_model)).to eq(render_in(:ruby, ruby_model))
    end
  end

  it "keeps the hash and JSON renderings of the same document equal" do
    instance = NativeKvDifferentialSpec::BothFormats.new(
      note: "n", tags: ["t1"],
    )
    rendered = render_in(:ruby, instance)
    expect(JSON.parse(rendered[:json]))
      .to eq(JSON.parse(JSON.generate(rendered[:hash])))
    expect(rendered[:json]).to include('"code":"X"')
    expect(rendered[:json]).to include('"tags":["t1"]')
  end

  it "compiles a root mapping as a root child_map row" do
    plan = Lutaml::Native.plan_for(
      NativeKvDifferentialSpec::RootKeyOnly, :json, :default
    )
    expect(plan).to be_a(Lutaml::Native::PlanEntry)
    expect(plan.emit_fusible).to be(true)
    expect(plan.result.emission_compatible).to be(true)

    row = plan.result.root_node.rows.first
    expect(row.kind).to eq(:child_map)
    expect(row.root).to be(true)
    expect(row.keys_only).to be(true)
    wire_row = plan.result.graph[:plans].values.first[:rows].first
    expect(wire_row[:kind]).to eq("child_map")
    expect(wire_row[:root]).to be(true)
  end

  it "keeps class-level polymorphic maps on the fused lane without fallback" do
    instance = NativeKvDifferentialSpec::PolyMapDoc.new(
      shape: NativeKvDifferentialSpec::PolyMapCircle.new(
        _class: "NativeKvDifferentialSpec::PolyMapCircle",
        name: "c", radius: 2
      ),
      shapes: [
        NativeKvDifferentialSpec::PolyMapSquare.new(
          _class: "NativeKvDifferentialSpec::PolyMapSquare",
          name: "s", side: 3
        ),
        NativeKvDifferentialSpec::PolyMapBase.new(
          _class: "NativeKvDifferentialSpec::PolyMapBase",
          name: "bare",
        ),
      ],
    )
    ruby = render_in(:ruby, instance)
    use_lane(:auto) do
      Lutaml::Model::Config.native_strict = true
      expect(instance.to_json).to eq(ruby[:json])
      expect(instance.to_hash).to eq(ruby[:hash])
      hydrated = NativeKvDifferentialSpec::PolyMapDoc.from_json(ruby[:json])
      expect(hydrated.shape).to be_a(NativeKvDifferentialSpec::PolyMapCircle)
      expect(hydrated.shape.radius).to eq(2)
      expect(hydrated.shapes.map(&:class)).to eq(
        [
          NativeKvDifferentialSpec::PolyMapSquare,
          NativeKvDifferentialSpec::PolyMapBase,
        ],
      )
    end
  end

  it "keeps value-level polymorphic maps on the fused lane without fallback" do
    instance = NativeKvDifferentialSpec::PolyDoc.new(
      source: NativeKvDifferentialSpec::PolyMac.new(
        kind: "mac", label: "m", arch: "arm64",
      ),
      sources: [
        NativeKvDifferentialSpec::PolyWin.new(
          kind: "win", label: "w", edition: "11",
        ),
      ],
    )
    plan = Lutaml::Native.plan_for(
      NativeKvDifferentialSpec::PolyDoc, :json, :default
    )
    expect(plan).to be_a(Lutaml::Native::PlanEntry)
    expect(plan.result.requires_fused).to be(true)
    expect(plan.emit_fusible).to be(true)
    row = plan.result.graph[:plans]["NativeKvDifferentialSpec::PolyDoc@default"][:rows]
      .find { |item| item[:wire] == "sources" }
    expect(row[:polymorphic_map][:discriminator]).to eq("kind")
    expect(row[:polymorphic_map][:fallthrough]).to eq(
      "NativeKvDifferentialSpec::PolySource@default",
    )

    ruby = render_in(:ruby, instance)
    use_lane(:auto) do
      Lutaml::Model::Config.native_strict = true
      expect(instance.to_json).to eq(ruby[:json])
      hydrated = NativeKvDifferentialSpec::PolyDoc.from_json(ruby[:json])
      expect(hydrated.source).to be_a(NativeKvDifferentialSpec::PolyMac)
      expect(hydrated.source.arch).to eq("arm64")
      expect(hydrated.sources.map(&:class)).to eq(
        [NativeKvDifferentialSpec::PolyWin],
      )
      expect(hydrated.sources.first.edition).to eq("11")
    end
  end

  it "omits unencoded proc defaults on emission like the Ruby lane" do
    instance = NativeKvDifferentialSpec::ProcDefault.new
    ruby = render_in(:ruby, instance)
    expect(ruby[:json]).not_to include("flag")
    expect(ruby[:json]).not_to include("count")
    use_lane(:auto) do
      Lutaml::Model::Config.native_strict = true
      expect(instance.to_json).to eq(ruby[:json])
      expect(instance.to_hash).to eq(ruby[:hash])
    end

    assigned = NativeKvDifferentialSpec::ProcDefault.new
    assigned.label = "l"
    ruby_assigned = render_in(:ruby, assigned)
    use_lane(:auto) do
      Lutaml::Model::Config.native_strict = true
      expect(assigned.to_json).to eq(ruby_assigned[:json])
      expect(assigned.to_hash).to eq(ruby_assigned[:hash])
    end

    hydrated = hydrate_in(
      :ruby, NativeKvDifferentialSpec::ProcDefault, '{"label":"x"}'
    )
    ruby_hydrated = render_in(:ruby, hydrated)
    expect(ruby_hydrated[:json]).to include('"flag":false')
    use_lane(:auto) do
      Lutaml::Model::Config.native_strict = true
      expect(hydrated.to_json).to eq(ruby_hydrated[:json])
      expect(hydrated.to_hash).to eq(ruby_hydrated[:hash])
    end
  end
end
