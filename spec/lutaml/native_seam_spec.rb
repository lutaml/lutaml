# frozen_string_literal: true

require "spec_helper"

module NativeSeamSpec
  class Child < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :count, :integer

    key_value do
      map "label", to: :label
      map "count", to: :count
    end
  end

  class Widget < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :flag, :boolean
    attribute :ratio, :float
    attribute :part, Child
    attribute :parts, Child, collection: true
    attribute :tags, :string, collection: true
    attribute :note, :string, default: "d"
    attribute :nil_rendered, :string

    key_value do
      map "name", to: :name
      map "flag", to: :flag
      map "ratio", to: :ratio
      map "part", to: :part
      map "parts", to: :parts
      map "tags", to: :tags
      map "note", to: :note
      map "nil_rendered", to: :nil_rendered, render_nil: :as_nil
    end
  end

  class AliasName < Lutaml::Model::Serializable
    attribute :full_name, :string

    key_value do
      map "full_name", to: :full_name
      map "fullName", to: :full_name
    end
  end

  class WireFloat < Lutaml::Model::Serializable
    attribute :molecular_weight, :float
    attribute :identifiers, :string, collection: true

    key_value do
      map "molecularWeight", to: :molecular_weight
      map "identifiers", to: :identifiers
    end
  end

  class ExtraFields < Lutaml::Model::Serializable
    attribute :known, :string
    attribute :extra, :hash

    key_value do
      map "known", to: :known
      map_unmapped to: :extra
    end
  end

  class Defaults < Lutaml::Model::Serializable
    attribute :title, :string, default: "t"
    attribute :size, :integer, default: 7
    attribute :flag, :boolean, default: true
    attribute :items, :string, collection: true, initialize_empty: true
    attribute :computed, :string, default: -> { "p" }

    key_value do
      map "title", to: :title
      map "size", to: :size
      map "flag", to: :flag
      map "items", to: :items
      map "computed", to: :computed
    end
  end

  class Node < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :child, Node
    attribute :children, Node, collection: true

    key_value do
      map "name", to: :name
      map "child", to: :child
      map "children", to: :children
    end
  end

  class WalkDefault < Lutaml::Model::Serializable
    attribute :child, Child, default: -> { Child.new(label: "d") }
    attribute :name, :string

    key_value do
      map "child", to: :child
      map "name", to: :name
    end
  end

  class CustomInitialize < Lutaml::Model::Serializable
    attribute :name, :string

    key_value { map "name", to: :name }

    attr_reader :constructed

    def initialize(**attrs)
      @constructed = true
      super
    end
  end

  class CustomNew < Lutaml::Model::Serializable
    attribute :name, :string

    key_value { map "name", to: :name }

    def self.new(**attrs)
      super
    end
  end

  class CustomSerialization < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map "name", to: :name, with: { to: :custom_to }
    end

    def custom_to(_model, doc)
      doc["name"] = "custom"
    end
  end

  class IntegerOnly < Lutaml::Model::Serializable
    attribute :value, :integer

    key_value { map "value", to: :value }
  end

  class PolyShape < Lutaml::Model::Serializable
    attribute :kind, :string, polymorphic_class: true
    attribute :name, :string

    hsh do
      map "kind", to: :kind, polymorphic_map: {
        "NativeSeamSpec::PolyCircle" => "NativeSeamSpec::PolyCircle",
        "NativeSeamSpec::PolySquare" => "NativeSeamSpec::PolySquare",
        "NativeSeamSpec::PolyShape" => "NativeSeamSpec::PolyShape",
      }
      map "name", to: :name
    end
  end

  class PolyCircle < PolyShape
    attribute :radius, :integer

    hsh do
      map "kind", to: :kind
      map "name", to: :name
      map "radius", to: :radius
    end
  end

  class PolySquare < PolyShape
    attribute :side, :integer

    hsh do
      map "kind", to: :kind
      map "name", to: :name
      map "side", to: :side
    end
  end

  class PolySheet < Lutaml::Model::Serializable
    attribute :shapes, PolyShape, collection: true
    attribute :first, PolyShape

    hsh do
      map "shapes", to: :shapes
      map "first", to: :first
    end
  end

  # An LSP-style range: two rows typed by one model class, the second
  # under a wire name that differs from its attribute name.
  class Position < Lutaml::Model::Serializable
    attribute :line, :integer
    attribute :character, :integer

    key_value do
      map "line", to: :line
      map "character", to: :character
    end
  end

  class Span < Lutaml::Model::Serializable
    attribute :start, Position
    attribute :finish, Position

    key_value do
      map "start", to: :start
      map "end", to: :finish
    end
  end

  class Related < Lutaml::Model::Serializable
    attribute :range, Span
    attribute :message, :string

    key_value do
      map "range", to: :range
      map "message", to: :message
    end
  end

  class Finding < Lutaml::Model::Serializable
    attribute :range, Span
    attribute :start_line, :integer
    attribute :related, Related, collection: true

    key_value do
      map "range", to: :range
      map "startLine", to: :start_line
      map "related", to: :related
    end
  end

  # lutaml#1972: a nested item with an associated model used to send the
  # emission down the fused plan lane, which skipped these defaults.
  class RenderDefaultChild < Lutaml::Model::Serializable
    attribute :kind, :string, default: "label"
    attribute :text, :string

    json do
      map "kind", to: :kind, render_default: true
      map "text", to: :text
    end
  end

  class RenderDefaultParent < Lutaml::Model::Serializable
    attribute :dim, :string, default: "0.1"
    attribute :notation, :string
    attribute :child, RenderDefaultChild
    attribute :children, RenderDefaultChild, collection: true, default: -> { [] }

    json do
      map "dim", to: :dim, render_default: true
      map "notation", to: :notation
      map "child", to: :child
      map "children", to: :children
    end
  end

  # lutaml#1983: a child_map plan is not fusible; it hydrates through the
  # Ruby-side instantiator over the extension's attribute-keyed Hash.
  class ChildMapEntry < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :value, :string

    key_value do
      map "name", to: :name
      map "value", to: :value
    end
  end

  class ChildMapHolder < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :entries, ChildMapEntry, collection: true

    key_value do
      map "title", to: :title
      map "entries", to: :entries, child_mappings: {
        name: :key,
        value: :value,
      }
    end
  end

  FORMATS = %i[json yaml toml hash].freeze

  def self.attributes_state(model)
    model.class.attributes(model.lutaml_register).keys.to_h do |name|
      [name, [model.public_send(name), model.using_default?(name)]]
    end
  end
end

RSpec.describe "Lutaml::Native key-value seam" do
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
    end
  end

  before do
    Lutaml::Model::Config.native_kv_lane = :auto
    Lutaml::Model::Config.native_strict = false
  end

  def native_compatible?
    Lutaml::Native.plan_path_compatible?
  end

  describe "configuration" do
    it "defaults to the auto lane with strict containment off" do
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:auto)
      expect(Lutaml::Model::Config.native_lane).to eq(:auto)
      expect(Lutaml::Model::Config.native_strict).to be(false)
      expect(Lutaml::Model::Config.native_fallback_strict).to be(false)
      expect(Lutaml::Model::Config.native_kv_min_nodes).to eq(16)
      expect(Lutaml::Model::Config.native_kv_min_bytes).to eq(512)
    end

    it "accepts the auto, native and pure-Ruby lane preferences" do
      Lutaml::Model::Config.native_kv_lane = :native
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:native)
      Lutaml::Model::Config.native_kv_lane = :ruby
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:ruby)
      Lutaml::Model::Config.native_lane = :pure_ruby
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:ruby)
      Lutaml::Model::Config.native_kv_lane = :auto
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:auto)
    end

    it "rejects unknown lane preferences" do
      expect { Lutaml::Model::Config.native_kv_lane = :unknown }
        .to raise_error(ArgumentError, /Unknown native_kv_lane/)
    end

    it "resets the lane preference and strict flag" do
      Lutaml::Model::Config.native_kv_lane = :ruby
      Lutaml::Model::Config.native_strict = true
      Lutaml::Model::Config.native_kv_min_nodes = 1
      Lutaml::Model::Config.native_kv_min_bytes = 1
      Lutaml::Model::Config.instance.reset!
      expect(Lutaml::Model::Config.native_kv_lane).to eq(:auto)
      expect(Lutaml::Model::Config.native_strict).to be(false)
      expect(Lutaml::Model::Config.native_kv_min_nodes).to eq(16)
      expect(Lutaml::Model::Config.native_kv_min_bytes).to eq(512)
    end

    it "exposes the capability floor and compatibility probe" do
      expect(Lutaml::Native::MIN_NATIVE_VERSION).to match(/\A\d+\.\d+\.\d+\z/)
      expect([true, false].include?(native_compatible?)).to be(true)
    end

    it "exposes the companion contract version and capability probe" do
      expect(Lutaml::Native.contract_version).to eq(1)
      expect(Lutaml::Native.capability?(:kv_hydrate)).to be(native_compatible?)
      expect(Lutaml::Native.capability?(:not_a_real_atom)).to be(false)
    end
  end

  describe "plan compiler" do
    it "builds a plan graph with scalar, model and unmapped rows" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::Widget, :json, :default
      )
      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      plans = result.graph[:plans]
      expect(plans.keys).to contain_exactly("NativeSeamSpec::Widget@default",
                                            "NativeSeamSpec::Child@default")
      widget = plans["NativeSeamSpec::Widget@default"]
      expect(widget[:plan_version]).to eq(1)
      expect(widget[:format]).to eq("json")
      expect(widget[:register]).to eq("default")
      name_row = widget[:rows].find { |row| row[:wire] == "name" }
      expect(name_row[:kind]).to eq("scalar")
      expect(name_row[:type]).to eq("string")
      expect(name_row[:absent_action]).to eq("set")
      part_row = widget[:rows].find { |row| row[:wire] == "part" }
      expect(part_row[:kind]).to eq("model")
      expect(part_row[:plan]).to eq("NativeSeamSpec::Child@default")
      nil_row = widget[:rows].find { |row| row[:wire] == "nil_rendered" }
      expect(nil_row[:render_nil]).to eq("as_nil")
      note_row = widget[:rows].find { |row| row[:wire] == "note" }
      expect(note_row[:default]).to eq("d")
    end

    it "compiles alias rows for one attribute and the unmapped envelope" do
      alias_result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::AliasName, :json, :default
      )
      wires = alias_result.graph[:plans].values.first[:rows].map { |row| row[:wire] }
      expect(wires).to eq(%w[full_name fullName])

      extra_result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::ExtraFields, :json, :default
      )
      plan = extra_result.graph[:plans].values.first
      expect(plan[:unmapped]).to eq(
        target: "extra", claimed: ["known"],
      )
    end

    it "compiles a recursive model as a self-referential plan" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::Node, :hash, :default
      )
      plan = result.graph[:plans]["NativeSeamSpec::Node@default"]
      child_row = plan[:rows].find { |row| row[:wire] == "child" }
      expect(child_row[:plan]).to eq("NativeSeamSpec::Node@default")
      expect(result.depth_guard).to be(true)
    end

    it "compiles class-level polymorphic maps and their concrete case plans" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::PolySheet, :hash, :default
      )
      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(result.requires_fused).to be(true)
      plans = result.graph[:plans]
      expect(plans.keys).to contain_exactly(
        "NativeSeamSpec::PolySheet@default",
        "NativeSeamSpec::PolyShape@default",
        "NativeSeamSpec::PolyCircle@default",
        "NativeSeamSpec::PolySquare@default",
      )
      row = plans["NativeSeamSpec::PolySheet@default"][:rows]
        .find { |item| item[:wire] == "first" }
      expect(row[:plan]).to eq("NativeSeamSpec::PolyShape@default")
      expect(row[:polymorphic_map][:discriminator]).to eq("kind")
      expect(row[:polymorphic_map][:cases]).to include(
        "NativeSeamSpec::PolyCircle" => "NativeSeamSpec::PolyCircle@default",
        "NativeSeamSpec::PolySquare" => "NativeSeamSpec::PolySquare@default",
        "NativeSeamSpec::PolyShape" => "NativeSeamSpec::PolyShape@default",
      )
    end

    it "compiles a custom initialize and refuses a custom self.new with a named reason" do
      init_result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::CustomInitialize, :json, :default
      )
      expect(init_result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(init_result.wire_keys).to include("name")

      new_result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::CustomNew, :json, :default
      )
      expect(new_result).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(new_result.reason).to include("custom self.new")
    end

    it "marks a custom serialization rule emission-incompatible" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::CustomSerialization, :json, :default
      )
      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(result.emission_compatible).to be(false)
      expect(result.emission_reason).to include("custom serialization method")
    end

    it "routes proc defaults to the interpretive absent action" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeSeamSpec::Defaults, :json, :default
      )
      rows = result.graph[:plans].values.first[:rows]
      computed = rows.find { |row| row[:wire] == "computed" }
      expect(computed[:absent_action]).to eq("walk")
      items = rows.find { |row| row[:wire] == "items" }
      expect(items[:empty_collection_default]).to be(true)
    end
  end

  describe "pure-Ruby lane" do
    it "always parses and serializes through the Ruby lane" do
      Lutaml::Model::Config.native_kv_lane = :ruby
      Lutaml::Model::Config.native_strict = true
      model = NativeSeamSpec::CustomInitialize.from_json('{"name":"x"}')
      expect(model.name).to eq("x")
      expect(NativeSeamSpec::CustomInitialize.to_json(model)).to eq('{"name":"x"}')
    end
  end

  describe "with the native extension loaded" do
    before do
      skip "lutaml_rs extension is not available" unless native_compatible?

      Lutaml::Model::Config.native_kv_min_nodes = 0
      Lutaml::Model::Config.native_kv_min_bytes = 0
    end

    after { Lutaml::Native.clear_cached_plans! }

    it "exposes a nil extension load error when loaded" do
      expect(Lutaml::Native.extension_load_error).to be_nil
    end

    def lanes_match?(model_class, input, format: :json)
      results = %i[ruby auto].to_h do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        model = model_class.public_send(:"from_#{format}", input)
        outputs = NativeSeamSpec::FORMATS.to_h do |out_format|
          output = begin
            model_class.public_send(:"to_#{out_format}", model)
          rescue StandardError => e
            "ERR #{e.class}: #{e.message}"
          end
          [out_format, output]
        end
        [lane, [NativeSeamSpec.attributes_state(model), outputs]]
      end
      Lutaml::Model::Config.native_kv_lane = :auto
      expect(results[:auto]).to eq(results[:ruby])
      true
    end

    it "hydrates and emits identical values across formats" do
      json = JSON.generate(
        "name" => "w", "flag" => true, "ratio" => 1.5,
        "part" => { "label" => "p", "count" => 2 },
        "parts" => [{ "label" => "a" }, { "label" => "b", "count" => 5 }],
        "tags" => %w[x y]
      )
      expect(lanes_match?(NativeSeamSpec::Widget, json)).to be(true)
    end

    it "matches aliases, render_nil, defaults and unmapped semantics" do
      expect(lanes_match?(NativeSeamSpec::AliasName, '{"fullName":"A"}'))
        .to be(true)
      expect(lanes_match?(NativeSeamSpec::Widget, '{"name":"w"}')).to be(true)
      expect(lanes_match?(NativeSeamSpec::Defaults, "{}")).to be(true)
      expect(lanes_match?(NativeSeamSpec::ExtraFields,
                          '{"known":"k","other":"x","n":5}')).to be(true)
    end

    it "renders render_default: true defaults with a nested associated model (#1972)" do
      json = JSON.generate(
        "notation" => "xsd",
        "child" => { "text" => "hello" },
        "children" => [{ "text" => "a", "kind" => "label" }],
      )
      expect(lanes_match?(NativeSeamSpec::RenderDefaultParent, json))
        .to be(true)

      doc = NativeSeamSpec::RenderDefaultParent.new(
        notation: "xsd",
        child: NativeSeamSpec::RenderDefaultChild.new(text: "hello"),
        children: [NativeSeamSpec::RenderDefaultChild.new(text: "a")],
      )
      %i[ruby auto].each do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        parsed = JSON.parse(doc.to_json)
        expect(parsed["dim"]).to eq("0.1"), "lane #{lane}: #{parsed.inspect}"
        expect(parsed["child"]["kind"]).to eq("label"), "lane #{lane}"
        expect(parsed["children"].first["kind"]).to eq("label"), "lane #{lane}"
      end
    end

    it "emits a render_default plan on the fused lane (#1993)" do
      parent = NativeSeamSpec::RenderDefaultParent.new(
        notation: "xsd",
        child: NativeSeamSpec::RenderDefaultChild.new(text: "hello"),
      )
      emitted = Lutaml::Native.emit_json_source(
        NativeSeamSpec::RenderDefaultParent, :default, parent, {}
      )
      expect(emitted).not_to equal(Lutaml::Native::NOT_HANDLED)
      parsed = JSON.parse(emitted)
      expect(parsed["dim"]).to eq("0.1")
      expect(parsed["child"]["kind"]).to eq("label")

      Lutaml::Model::Config.native_kv_lane = :ruby
      expect(JSON.parse(NativeSeamSpec::RenderDefaultParent.to_json(parent)))
        .to eq(parsed)
    end

    it "hydrates and emits a render_default plan on the fused lane without warning (#1983, #1993)" do
      plan = Lutaml::Native.plan_for(
        NativeSeamSpec::RenderDefaultParent, :json, :default
      )
      expect(plan.fusible).to be(true)
      expect(plan.emit_fusible).to be(true)

      json = JSON.generate(
        "notation" => "xsd",
        "child" => { "text" => "hello" },
        "children" => [{ "text" => "a" }],
      )
      model = nil
      expect do
        model = NativeSeamSpec::RenderDefaultParent.from_json(json)
      end.not_to output.to_stderr
      expect(model.dim).to eq("0.1")
      expect(model.child.kind).to eq("label")
      expect(model.children.map(&:kind)).to eq(["label"])
    end

    it "hydrates a child_map plan through the Ruby instantiator without warning (#1983)" do
      plan = Lutaml::Native.plan_for(
        NativeSeamSpec::ChildMapHolder, :json, :default
      )
      expect(plan.fusible).to be(false)

      json = JSON.generate(
        "title" => "t", "entries" => { "a" => "1", "b" => "2" },
      )
      model = nil
      expect do
        model = NativeSeamSpec::ChildMapHolder.from_json(json)
      end.not_to output.to_stderr
      expect(model.entries.map { |entry| [entry.name, entry.value] })
        .to eq([["a", "1"], ["b", "2"]])
      expect(NativeSeamSpec::ChildMapHolder.to_json(model))
        .to eq('{"title":"t","entries":{"a":"1","b":"2"}}')
    end

    it "warns once per model, format and reason for a repeated engine fallback (#1983)" do
      Lutaml::Model::Config.native_kv_lane = :native
      expect do
        NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}')
      end.to output(/native KV fallback for NativeSeamSpec::IntegerOnly/)
        .to_stderr
      expect do
        2.times { NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}') }
      end.not_to output.to_stderr
    end

    it "converts wire-aliased float scalars to JSON numbers" do
      json = '{"molecularWeight":180.16,"identifiers":["a","b"]}'
      expect(lanes_match?(NativeSeamSpec::WireFloat, json)).to be(true)
      model = NativeSeamSpec::WireFloat.from_json(json)
      expect(NativeSeamSpec::WireFloat.to_json(model))
        .to include('"molecularWeight":180.16')
    end

    it "matches hash-format symbols and child collections" do
      expect(lanes_match?(
               NativeSeamSpec::Widget,
               { "name" => "w", "part" => { "label" => "p" } },
               format: :hash,
             )).to be(true)
      expect(lanes_match?(
               NativeSeamSpec::Widget,
               '{"name":"w","part":{"label":"p"},"parts":[]}',
             )).to be(true)
    end

    it "preserves implicit complement residue across formats and nesting" do
      json = '{"name":"w","extra":1,"part":{"label":"p","kid_extra":2}}'
      expect(lanes_match?(NativeSeamSpec::Widget, json)).to be(true)

      states = %i[ruby auto].map do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        model = NativeSeamSpec::Widget.from_json(json)
        [
          model.complement.unknown_fields,
          model.part.complement.unknown_fields,
          model.to_json,
          NativeSeamSpec::Widget.to_json(model),
        ]
      end
      expect(states[0]).to eq(states[1])
    end

    it "keeps strict mode on the native lane for complement residue" do
      Lutaml::Model::Config.native_strict = true
      json = '{"name":"w","extra":1,"part":{"label":"p","kid_extra":2}}'

      native = NativeSeamSpec::Widget.from_json(json)
      Lutaml::Model::Config.native_kv_lane = :ruby
      ruby = NativeSeamSpec::Widget.from_json(json)

      expect(native.to_json).to eq(ruby.to_json)
      expect(native.complement.unknown_fields).to eq(ruby.complement.unknown_fields)
      expect(native.part.complement.unknown_fields)
        .to eq(ruby.part.complement.unknown_fields)
    end

    it "matches an explicit complement option on both lanes" do
      json = '{"name":"w","part":{"label":"p"}}'
      outputs = %i[ruby auto].map do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        model = NativeSeamSpec::Widget.from_json(json)
        complement = Lutaml::Model::Complement.new(format: :json)
          .add_unknown_field("extra", 1)
        [
          NativeSeamSpec::Widget.to_json_with_complement(model, complement),
          NativeSeamSpec::Widget.to_hash_with_complement(model, complement),
        ]
      end
      expect(outputs[0]).to eq(outputs[1])
      expect(outputs[0][0]).to include('"extra":1')
    end

    it "keeps tiny documents on the Ruby lane in auto mode by default" do
      Lutaml::Model::Config.native_kv_min_nodes = 16
      Lutaml::Model::Config.native_kv_min_bytes = 512
      model = nil
      expect do
        model = NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}')
      end.not_to output.to_stderr
      expect(model.value).to eq(150)
    end

    it "emits integers as numbers under wire names that differ from the attribute" do
      Lutaml::Model::Config.native_kv_min_nodes = 16
      Lutaml::Model::Config.native_kv_min_bytes = 512
      span = lambda do |line|
        NativeSeamSpec::Span.new(
          start: NativeSeamSpec::Position.new(line: line, character: 4),
          finish: NativeSeamSpec::Position.new(line: line + 1, character: 9),
        )
      end
      finding = NativeSeamSpec::Finding.new(
        range: span.call(1), start_line: 1,
        related: Array.new(5) do |index|
          NativeSeamSpec::Related.new(range: span.call(index + 10), message: "m")
        end
      )
      allow(Lutaml::Native).to receive(:emit_model_json).and_call_original
      allow(Lutaml::Native).to receive(:emit_model_wire).and_call_original

      native = %i[json yaml hash].to_h do |format|
        [format, NativeSeamSpec::Finding.public_send(:"to_#{format}", finding)]
      end
      Lutaml::Model::Config.native_kv_lane = :ruby
      ruby = %i[json yaml hash].to_h do |format|
        [format, NativeSeamSpec::Finding.public_send(:"to_#{format}", finding)]
      end

      expect(Lutaml::Native).to have_received(:emit_model_json)
      expect(Lutaml::Native).to have_received(:emit_model_wire).at_least(:once)
      expect(native).to eq(ruby)
      parsed = JSON.parse(native[:json])
      expect(parsed["startLine"]).to eq(1)
      expect(parsed["range"]["end"]).to eq("line" => 2, "character" => 9)
      expect(parsed["related"].map { |item| item["range"]["end"]["line"] })
        .to eq([11, 12, 13, 14, 15])
      expect(native[:hash]["range"]["end"]).to eq("line" => 2, "character" => 9)
    end

    it "lets strict mode bypass the small-document size gate" do
      Lutaml::Model::Config.native_kv_min_nodes = 16
      Lutaml::Model::Config.native_kv_min_bytes = 512
      Lutaml::Model::Config.native_strict = true
      expect do
        NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}')
      end.to raise_error(Lutaml::Native::FallbackError, /native KV fallback/)
    end

    it "honours configured size-gate thresholds" do
      Lutaml::Model::Config.native_kv_min_nodes = 0
      Lutaml::Model::Config.native_kv_min_bytes = 0
      expect(Lutaml::Model::Config.native_kv_min_nodes).to eq(0)
      expect do
        NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}')
      end.to output(/native KV fallback for NativeSeamSpec::IntegerOnly/)
        .to_stderr
    end

    it "keeps strict mode silent and passing on supported shapes" do
      Lutaml::Model::Config.native_strict = true
      model = NativeSeamSpec::Widget.from_json(
        '{"name":"w","part":{"label":"p"}}',
      )
      expect(model.part.label).to eq("p")
      expect(NativeSeamSpec::Widget.to_json(model))
        .to eq('{"name":"w","part":{"label":"p"},"note":"d","nil_rendered":null}')
    end

    it "runs a custom initialize and raises in strict mode for unsupported construction shapes" do
      Lutaml::Model::Config.native_strict = true
      model = NativeSeamSpec::CustomInitialize.from_json('{"name":"x"}')
      expect(model.name).to eq("x")
      expect(model.constructed).to be(true)
      expect(NativeSeamSpec::CustomInitialize.to_json(model))
        .to eq('{"name":"x"}')
      expect { NativeSeamSpec::CustomNew.from_json('{"name":"x"}') }
        .to raise_error(Lutaml::Native::FallbackError, /custom self\.new/)
      built = NativeSeamSpec::CustomSerialization.from_json('{"name":"x"}')
      expect { NativeSeamSpec::CustomSerialization.to_json(built) }
        .to raise_error(Lutaml::Native::FallbackError, /custom serialization/)
    end

    it "falls back silently for interpretive-walk plan shapes" do
      Lutaml::Model::Config.native_kv_lane = :native
      model = nil
      expect do
        model = NativeSeamSpec::WalkDefault.from_json('{"name":"x"}')
      end.not_to output.to_stderr
      expect(model.child.label).to eq("d")

      expect do
        model = NativeSeamSpec::WalkDefault.from_yaml("---\nname: x\n")
      end.not_to output.to_stderr
      expect(model.child.label).to eq("d")
    end

    it "raises in strict mode when the engine falls back per parse" do
      Lutaml::Model::Config.native_strict = true
      expect { NativeSeamSpec::WalkDefault.from_json('{"name":"x"}') }
        .to raise_error(Lutaml::Native::FallbackError,
                        /native KV plan unavailable/)
      model = NativeSeamSpec::WalkDefault.from_json(
        '{"name":"x","child":{"label":"c"}}',
      )
      expect(model.child.label).to eq("c")
    end

    it "warns and falls back when the engine aborts a parse" do
      Lutaml::Model::Config.native_kv_lane = :native
      model = nil
      expect do
        model = NativeSeamSpec::IntegerOnly.from_json('{"value":"1.5e2"}')
      end.to output(/native KV fallback for NativeSeamSpec::IntegerOnly/)
        .to_stderr
      expect(model.value).to eq(150)
    end

    it "hydrates and emits a custom-initialize model on the native lane" do
      model = nil
      expect do
        Lutaml::Model::Config.native_strict = true
        model = NativeSeamSpec::CustomInitialize.from_json('{"name":"x"}')
      end.not_to output.to_stderr
      expect(model).to be_a(NativeSeamSpec::CustomInitialize)
      expect(model.name).to eq("x")
      expect(model.constructed).to be(true)
      expect(NativeSeamSpec::CustomInitialize.to_json(model))
        .to eq('{"name":"x"}')
      plan = Lutaml::Native.plan_for(
        NativeSeamSpec::CustomInitialize, :json, :default
      )
      expect(plan).to be_a(Lutaml::Native::PlanEntry)
    end

    it "handles construction-hook model classes" do
      custom_init = NativeSeamSpec::CustomInitialize.from_json('{"name":"x"}')
      expect(custom_init.name).to eq("x")
      expect(custom_init.constructed).to be(true)
      expect(NativeSeamSpec::CustomNew.from_json('{"name":"x"}').name)
        .to eq("x")
      expect(NativeSeamSpec::CustomSerialization.to_json(
               NativeSeamSpec::CustomSerialization.from_json('{"name":"x"}'),
             )).to eq('{"name":"custom"}')
    end

    it "retires cached plans when the context generation changes or clears" do
      Lutaml::Model::GlobalContext.clear_caches
      first = Lutaml::Native.plan_for(NativeSeamSpec::Widget, :json, :default)
      expect(Lutaml::Native.plan_cache_size).to eq(1)

      Lutaml::Model::GlobalContext.clear_caches
      expect(Lutaml::Native.plan_cache_size).to eq(0)

      second = Lutaml::Native.plan_for(NativeSeamSpec::Widget, :json, :default)
      expect(second.handle).not_to eq(first.handle)

      Lutaml::Model::GlobalContext.reset!
      generation = Lutaml::Model::GlobalContext.context_generation
      third = Lutaml::Native.plan_for(NativeSeamSpec::Widget, :json, :default)
      expect(third.handle.context_generation).to eq(generation)
      expect(third.handle).not_to eq(second.handle)
    end

    it "falls back for documents deeper than the native safe depth" do
      chain = { "name" => "leaf" }
      (Lutaml::Native::MAX_NATIVE_DEPTH + 5).times do
        chain = { "name" => "n", "child" => chain }
      end
      model = NativeSeamSpec::Node.from_hash(chain)
      depth = 0
      while model.child
        depth += 1
        model = model.child
      end
      expect(depth).to eq(Lutaml::Native::MAX_NATIVE_DEPTH + 5)
    end

    it "hydrates and emits chains at the native safe depth without recursion" do
      chain = { "name" => "leaf" }
      Lutaml::Native::MAX_NATIVE_DEPTH.times do |index|
        chain = { "name" => "n#{index}", "child" => chain }
      end
      Lutaml::Model::Config.native_kv_lane = :native
      Lutaml::Model::Config.native_strict = true
      model = NativeSeamSpec::Node.from_hash(chain)
      emitted = NativeSeamSpec::Node.to_hash(model)
      depth = 0
      while model.child
        depth += 1
        model = model.child
      end
      expect(depth).to eq(Lutaml::Native::MAX_NATIVE_DEPTH)
      expect(model.name).to eq("leaf")
      expect(emitted["name"]).to eq("n#{Lutaml::Native::MAX_NATIVE_DEPTH - 1}")
      expect(emitted["child"]).to be_a(Hash)
    end
  end

  describe "with the native extension unavailable" do
    before do
      skip "lutaml_rs extension is loaded" if native_compatible?
    end

    it "records why the native extension did not load" do
      expect(Lutaml::Native.extension_load_error).to be_a(Exception)
    end

    it "keeps the Ruby lane behavior unchanged in auto mode" do
      model = NativeSeamSpec::Widget.from_json('{"name":"w"}')
      expect(model.name).to eq("w")
      expect(NativeSeamSpec::Widget.to_json(model))
        .to eq('{"name":"w","note":"d","nil_rendered":null}')
    end

    it "raises in strict mode because the native lane is unavailable" do
      Lutaml::Model::Config.native_strict = true
      expect { NativeSeamSpec::Widget.from_json('{"name":"w"}') }
        .to raise_error(Lutaml::Native::FallbackError, /unavailable/)
    end
  end
end
