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
end
