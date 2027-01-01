# frozen_string_literal: true

require "spec_helper"

# Value-level polymorphic mappings (`polymorphic: { attribute:, class_map: }`
# on a key-value mapping rule) lowered into native KV plans.
#
# Ceradoc's CoreModel attaches the map to rules whose model-typed attributes
# are marked `polymorphic_class: true`; ceradoc-mirror attaches it to plain
# model-typed collection rules. Both shapes dispatch on a discriminator
# field carried by each child object itself and fall back to the declared
# type when the discriminator is missing or unmapped, exactly as
# Attribute#resolve_polymorphic_class does. The tests below use real model
# classes (no doubles) and check plan eligibility, the plan wire, and
# hydration/emission parity between the Ruby and native lanes.
module NativeKvValuePolymorphicSpec
  # CoreModel-shaped hierarchy: every Base subclass registers itself in
  # TYPE_TO_CLASS (demodulized class name -> full class name) and gets a
  # generated key_value mapping with `render_empty: true` on its rules,
  # `render_default: true` on the type discriminator and on collections,
  # and CoreModel::POLYMORPHIC on attributes marked `polymorphic_class`.
  module Ceradoc
    TYPE_TO_CLASS = {} # rubocop:disable Style/MutableConstant -- populated by the walker, frozen after
    POLYMORPHIC = { attribute: "type", class_map: TYPE_TO_CLASS }.freeze

    class Base < Lutaml::Model::Serializable
      attribute :type, :string,
                default: -> { self.class.name.split("::").last }
      attribute :id, :string
      attribute :title, :string
      attribute :children, Base, collection: true, polymorphic_class: true
      attribute :caption, Base, polymorphic_class: true
    end

    class DocumentBlock < Base; end

    class SectionBlock < Base
      attribute :level, :integer
    end

    class ParagraphBlock < Base
      attribute :text, :string
    end

    [Base, DocumentBlock, SectionBlock, ParagraphBlock].each do |klass|
      TYPE_TO_CLASS[klass.name.split("::").last] = klass.name
    end
    TYPE_TO_CLASS.freeze

    def self.declare(klass)
      attrs = klass.attributes
      polymorphic = POLYMORPHIC
      klass.key_value do
        map "type", to: :type, render_default: true
        attrs.each do |name, attr|
          next if name == :type

          model_typed = attr.type.is_a?(Class) &&
            attr.type < Lutaml::Model::Serializable
          options = { render_empty: true }
          options[:render_default] = true unless
            model_typed && !attr.collection?
          options[:polymorphic] = polymorphic if attr.polymorphic?
          map name.to_s, to: name, **options
        end
      end
    end

    [Base, DocumentBlock, SectionBlock, ParagraphBlock].each do |klass|
      declare(klass)
    end
  end

  # ceradoc-mirror-shaped hierarchy: plain model-typed attributes whose
  # mapping rules alone carry the value-level polymorphic config.
  module Mirror
    NODE_TYPE_TO_CLASS = {} # rubocop:disable Style/MutableConstant -- populated by the walker, frozen after
    MARK_TYPE_TO_CLASS = {} # rubocop:disable Style/MutableConstant -- populated by the walker, frozen after
    NODE_POLYMORPHIC = {
      attribute: "type",
      class_map: NODE_TYPE_TO_CLASS,
    }.freeze
    MARK_POLYMORPHIC = {
      attribute: "type",
      class_map: MARK_TYPE_TO_CLASS,
    }.freeze

    class Mark < Lutaml::Model::Serializable
      PM_TYPE = "mark"
      attribute :type, :string, default: -> { self.class::PM_TYPE }
    end

    class Bold < Mark
      PM_TYPE = "strong"
    end

    class LinkAttrs < Lutaml::Model::Serializable
      attribute :href, :string
      attribute :target, :string

      key_value do
        map "href", to: :href
        map "target", to: :target
      end
    end

    class Link < Mark
      PM_TYPE = "link"
      attribute :attrs, LinkAttrs
    end

    class Node < Lutaml::Model::Serializable
      PM_TYPE = "node"
      attribute :type, :string, default: -> { self.class::PM_TYPE }
      attribute :content, Node, collection: true
      attribute :marks, Mark, collection: true
      attribute :caption, Node
      attribute :label, :string
    end

    class Document < Node
      PM_TYPE = "doc"
    end

    class Section < Node
      PM_TYPE = "section"
      attribute :level, :integer
    end

    class Paragraph < Node
      PM_TYPE = "paragraph"
      attribute :text, :string
    end

    [Node, Document, Section, Paragraph].each do |klass|
      NODE_TYPE_TO_CLASS[klass::PM_TYPE] = klass.name
    end
    NODE_TYPE_TO_CLASS.freeze
    [Mark, Bold, Link].each do |klass|
      MARK_TYPE_TO_CLASS[klass::PM_TYPE] = klass.name
    end
    MARK_TYPE_TO_CLASS.freeze

    def self.declare_mark(klass)
      attrs = klass.attributes
      klass.key_value do
        map "type", to: :type, render_default: true
        attrs.each_key do |name|
          next if name == :type

          map name.to_s, to: name
        end
      end
    end

    def self.declare_node(klass)
      attrs = klass.attributes
      node_type = Node
      mark_type = Mark
      node_polymorphic = NODE_POLYMORPHIC
      mark_polymorphic = MARK_POLYMORPHIC
      klass.key_value do
        map "type", to: :type, render_default: true
        attrs.each do |name, attr|
          next if name == :type

          type = attr.type
          options = {}
          if type.is_a?(Class) && type <= node_type
            options[:polymorphic] = node_polymorphic
          elsif type.is_a?(Class) && type <= mark_type
            options[:polymorphic] = mark_polymorphic
          end
          map name.to_s, to: name, **options
        end
      end
    end

    [Mark, Bold, Link].each { |klass| declare_mark(klass) }
    [Node, Document, Section, Paragraph].each { |klass| declare_node(klass) }
  end

  # Mirrors ceradoc-mirror's real class layout: concrete cases are nested
  # inside a class (`...::Node::Paragraph`), not just inside modules. The
  # native host must walk constants through intermediate classes.
  module NestedClass
    class Node < Lutaml::Model::Serializable
      TYPE_TO_CLASS = {} # rubocop:disable Style/MutableConstant -- populated by the walker, frozen after
      POLYMORPHIC = { attribute: "type", class_map: TYPE_TO_CLASS }.freeze
      PM_TYPE = "node"

      attribute :type, :string, default: -> { self.class::PM_TYPE }
      attribute :content, Node, collection: true
      attribute :label, :string

      class Paragraph < Node
        PM_TYPE = "paragraph"
        attribute :text, :string
      end

      class Root < Node
        PM_TYPE = "root"
      end
    end

    Node::TYPE_TO_CLASS["root"] = Node::Root.name
    Node::TYPE_TO_CLASS["paragraph"] = Node::Paragraph.name
    Node::TYPE_TO_CLASS.freeze

    def self.declare(klass)
      attrs = klass.attributes
      node_type = Node
      polymorphic = Node::POLYMORPHIC
      klass.key_value do
        map "type", to: :type, render_default: true
        attrs.each do |name, attr|
          next if name == :type

          options = {}
          type = attr.type
          if type.is_a?(Class) && type <= node_type
            options[:polymorphic] = polymorphic
          end
          map name.to_s, to: name, **options
        end
      end
    end

    [Node, Node::Root, Node::Paragraph].each { |klass| declare(klass) }
  end

  # Exact DefinitionItem/ListItem equivalents: custom initialize with
  # DefinitionItem's terms seeding from term and ListItem's nested ->
  # nested_list constructor alias and accessor alias.
  module CustomInitModels
    class DefinitionItemLike < Lutaml::Model::Serializable
      attribute :type, :string,
                default: -> { self.class.name.split("::").last }
      attribute :term, :string
      attribute :terms, :string, collection: true, default: []
      attr_reader :term_children

      def initialize(args = {})
        @term_children = args.delete(:term_children) || []
        super
        self.terms = [term].compact if terms.empty? && !term.to_s.empty?
      end

      key_value do
        map "type", to: :type, render_default: true
        map "term", to: :term
        map "terms", to: :terms
      end
    end

    class NestedListLike < Lutaml::Model::Serializable
      attribute :type, :string,
                default: -> { self.class.name.split("::").last }
      attribute :items, :string, collection: true

      key_value do
        map "type", to: :type, render_default: true
        map "items", to: :items
      end
    end

    class ListItemLike < Lutaml::Model::Serializable
      attribute :type, :string,
                default: -> { self.class.name.split("::").last }
      attribute :marker, :string
      attribute :content, :string
      attribute :nested_list, NestedListLike, polymorphic_class: true

      def initialize(args = {})
        args[:nested_list] = args.delete(:nested) if args.key?(:nested)
        super
      end

      def nested
        nested_list
      end

      def nested=(value)
        self.nested_list = value
      end

      key_value do
        map "type", to: :type, render_default: true
        map "marker", to: :marker
        map "content", to: :content
        map "nested_list", to: :nested_list, polymorphic: {
          attribute: "type",
          class_map: {
            "NestedListLike" => "NativeKvValuePolymorphicSpec::CustomInitModels::NestedListLike",
          },
        }
      end
    end
  end

  # AsciiDoc-style mixed scalar/model polymorphic collection: the native
  # KV model row cannot carry scalar items, so the model stays on the
  # Ruby walk with a named reason.
  module ScalarMembers
    class Base < Lutaml::Model::Serializable
      attribute :model, :string

      key_value { map "model", to: :model }
    end

    class TextPiece < Base
      attribute :text, :string

      key_value { map "text", to: :text }
    end

    class MixedContent < Lutaml::Model::Serializable
      attribute :content, Base,
                collection: true,
                polymorphic: [Lutaml::Model::Type::String, TextPiece]

      key_value do
        map "content", to: :content, polymorphic: {
          attribute: "model",
          class_map: { "TextPiece" => TextPiece },
        }
      end
    end
  end

  # Direct value-level mapping shapes: string config keys, symbol
  # class_map keys, Class and String class_map values, singular and
  # collection rows, a wire discriminator that differs from the target
  # attribute name, and the refused/unsupported forms.
  module Forms
    class Animal < Lutaml::Model::Serializable
      attribute :kind, :string
      attribute :name, :string

      key_value do
        map "kind", to: :kind
        map "name", to: :name
      end
    end

    class Dog < Animal
      attribute :bark, :boolean

      key_value { map "bark", to: :bark }
    end

    class Cat < Animal
      attribute :meow, :boolean

      key_value { map "meow", to: :meow }
    end

    class Zoo < Lutaml::Model::Serializable
      attribute :star, Animal
      attribute :animals, Animal, collection: true

      key_value do
        map "star", to: :star, polymorphic: {
          "attribute" => "kind",
          "class_map" => {
            dog: Dog,
            "cat" => "NativeKvValuePolymorphicSpec::Forms::Cat",
            "animal" => Animal,
          },
        }
        map "animals", to: :animals, render_empty: true, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
            cat: Cat,
            "animal" => "NativeKvValuePolymorphicSpec::Forms::Animal",
          },
        }
      end
    end

    class WireAnimal < Lutaml::Model::Serializable
      attribute :kind, :string
      attribute :name, :string

      key_value do
        map "kindWire", to: :kind
        map "name", to: :name
      end
    end

    class WireDog < WireAnimal
      attribute :bark, :boolean

      key_value { map "bark", to: :bark }
    end

    class WireZoo < Lutaml::Model::Serializable
      attribute :animals, WireAnimal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kindWire",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::WireDog",
          },
        }
      end
    end

    # Rule-level polymorphic config with a custom-method sibling rule
    # keeps the model on the interpretive walk; Attribute's class-map
    # lookup must dispatch the same way the compiled/native lanes do.
    class WalkZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true
      attribute :note, :string

      key_value do
        map "animals", to: :animals, polymorphic: {
          "attribute" => "kind",
          "class_map" => { dog: Dog, cat: Cat },
        }
        map "note", to: :note, with: { from: :note_from, to: :note_to }
      end

      def note_from(model, value)
        model.note = value.to_s
      end

      def note_to(model, doc)
        doc["note"] = model.note
      end
    end

    class ArrayZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: [Dog, Cat]
      end
    end

    class TrueZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: true
      end
    end

    class NoClassMapZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: { attribute: "kind" }
      end
    end

    class EmptyClassMapZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {},
        }
      end
    end

    class ConflictingClassMapZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: { "dog" => Dog, dog: Cat },
        }
      end
    end

    class NoConfigZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true, polymorphic_class: true

      key_value { map "animals", to: :animals }
    end

    class SymbolAttrZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: :kind,
          class_map: { dog: "NativeKvValuePolymorphicSpec::Forms::Dog" },
        }
      end
    end

    class CustomInitAnimal < Animal
      attr_reader :seeded

      def initialize(attrs = {})
        @seeded = true
        super
      end
    end

    class CustomInitZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
            "custom" => "NativeKvValuePolymorphicSpec::Forms::CustomInitAnimal",
          },
        }
      end
    end

    class CustomNewAnimal < Animal
      def self.new(**attrs)
        super
      end
    end

    class CustomNewZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
            "new" => "NativeKvValuePolymorphicSpec::Forms::CustomNewAnimal",
          },
        }
      end
    end

    class RangedAnimal < Animal
      attribute :tags, :string, collection: 1..2

      key_value do
        map "kind", to: :kind
        map "name", to: :name
        map "tags", to: :tags
      end
    end

    class RangedZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
            "ranged" => "NativeKvValuePolymorphicSpec::Forms::RangedAnimal",
          },
        }
      end
    end

    class GhostZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
            "ghost" => "NativeKvValuePolymorphicSpec::Forms::GhostAnimal",
          },
        }
      end
    end

    class MapEntry < Lutaml::Model::Serializable
      attribute :value, :string

      key_value { map "value", to: :value }
    end

    class MixedZoo < Lutaml::Model::Serializable
      attribute :animals, Animal, collection: true
      attribute :entries, MapEntry, collection: true

      key_value do
        map "animals", to: :animals, polymorphic: {
          attribute: "kind",
          class_map: {
            "dog" => "NativeKvValuePolymorphicSpec::Forms::Dog",
          },
        }
        map "entries", to: :entries, child_mappings: { value: :key }
      end
    end
  end

  def self.attributes_state(model)
    model.class.attributes(model.lutaml_register).keys.to_h do |name|
      [name, [model.public_send(name), model.using_default?(name)]]
    end
  end
end

RSpec.describe "Native KV value-level polymorphic mappings" do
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
      Lutaml::Native.clear_cached_plans! if defined?(Lutaml::Native)
    end
  end

  def use_lane(lane, strict: false, min_nodes: 0, min_bytes: 0)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = strict
    Lutaml::Model::Config.native_kv_min_nodes = min_nodes
    Lutaml::Model::Config.native_kv_min_bytes = min_bytes
    yield
  end

  def render_in(lane, model_class, instance, formats: %i[json hash])
    use_lane(lane) do
      formats.to_h do |format|
        [format, model_class.public_send(:"to_#{format}", instance)]
      end
    end
  end

  def hydrate_in(lane, model_class, input, format:)
    use_lane(lane) do
      model_class.public_send(:"from_#{format}", input)
    end
  end

  def ceradoc_instance
    c = NativeKvValuePolymorphicSpec::Ceradoc
    c::DocumentBlock.new(
      title: "",
      children: [
        c::SectionBlock.new(
          id: "s1", title: "Section", level: 1,
          caption: c::ParagraphBlock.new(text: "caption"),
          children: [
            c::ParagraphBlock.new(id: "p1", text: "hello"),
            c::ParagraphBlock.new(id: "p2", text: ""),
            c::ParagraphBlock.new(
              id: "p3", text: "nested",
              children: [c::ParagraphBlock.new(text: "deep")]
            ),
          ]
        ),
        c::ParagraphBlock.new(text: "tail", children: []),
      ],
    )
  end

  def mirror_instance
    m = NativeKvValuePolymorphicSpec::Mirror
    m::Section.new(
      level: 1,
      content: [
        m::Paragraph.new(
          text: "hello",
          marks: [
            m::Bold.new,
            m::Link.new(attrs: m::LinkAttrs.new(href: "https://x", target: "t")),
          ],
        ),
        m::Section.new(
          level: 2,
          content: [m::Paragraph.new(text: "deep")],
        ),
      ],
      caption: m::Paragraph.new(text: "caption"),
    )
  end

  describe "plan eligibility and wire shape" do
    it "plans Ceradoc-style value-level polymorphic rows and lower their wire map" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeKvValuePolymorphicSpec::Ceradoc::DocumentBlock, :json, :default
      )
      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(result.requires_fused).to be(true)
      expect(result.depth_guard).to be(true)
      expect(result.emission_compatible).to be(true)

      prefix = "NativeKvValuePolymorphicSpec::Ceradoc"
      plans = result.graph[:plans]
      expect(plans.keys).to contain_exactly(
        "#{prefix}::DocumentBlock@default",
        "#{prefix}::Base@default",
        "#{prefix}::SectionBlock@default",
        "#{prefix}::ParagraphBlock@default",
      )

      base_plan = "#{prefix}::Base@default"
      rows = plans["#{prefix}::DocumentBlock@default"][:rows]
      children = rows.find { |row| row[:wire] == "children" }
      expect(children[:kind]).to eq("model")
      expect(children[:plan]).to eq(base_plan)
      expect(children[:collection]).to be(true)
      expect(children[:render_empty]).to eq("empty")
      expect(children[:render_default]).to be(true)
      expect(children[:polymorphic_map][:discriminator]).to eq("type")
      expect(children[:polymorphic_map][:fallthrough]).to eq(base_plan)
      expect(children[:polymorphic_map][:cases]).to eq(
        "Base" => base_plan,
        "DocumentBlock" => "#{prefix}::DocumentBlock@default",
        "SectionBlock" => "#{prefix}::SectionBlock@default",
        "ParagraphBlock" => "#{prefix}::ParagraphBlock@default",
      )

      caption = rows.find { |row| row[:wire] == "caption" }
      expect(caption[:kind]).to eq("model")
      expect(caption[:collection]).to be(false)
      expect(caption[:plan]).to eq(base_plan)
      expect(caption[:polymorphic_map][:discriminator]).to eq("type")
      expect(caption[:polymorphic_map][:fallthrough]).to eq(base_plan)
    end

    it "carries the value-level descriptor on the compiled group row" do
      prefix = "NativeKvValuePolymorphicSpec::Ceradoc"
      group = Lutaml::KeyValue::Transform.kv_group_plan(
        NativeKvValuePolymorphicSpec::Ceradoc::DocumentBlock, :json, :default
      )
      expect(group).to be_truthy
      value_poly = Lutaml::KeyValue::Transform::ValuePolymorphic
      children_row = group.find { |row| row[0].name == "children" }
      expect(children_row[6]).to be_a(value_poly)
      expect(children_row[6].discriminator).to eq("type")
      expect(children_row[6].class_map).to eq(
        "Base" => "#{prefix}::Base",
        "DocumentBlock" => "#{prefix}::DocumentBlock",
        "SectionBlock" => "#{prefix}::SectionBlock",
        "ParagraphBlock" => "#{prefix}::ParagraphBlock",
      )
    end

    it "plans Mirror-style rule-only polymorphic maps for content and marks" do
      result = Lutaml::Native::PlanBuilder.build(
        NativeKvValuePolymorphicSpec::Mirror::Document, :json, :default
      )
      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(result.requires_fused).to be(true)
      expect(result.depth_guard).to be(true)
      expect(result.emission_compatible).to be(true)

      prefix = "NativeKvValuePolymorphicSpec::Mirror"
      plans = result.graph[:plans]
      expect(plans.keys).to include(
        "#{prefix}::Node@default",
        "#{prefix}::Document@default",
        "#{prefix}::Section@default",
        "#{prefix}::Paragraph@default",
        "#{prefix}::Mark@default",
        "#{prefix}::Bold@default",
        "#{prefix}::Link@default",
        "#{prefix}::LinkAttrs@default",
      )
      node_rows = plans["#{prefix}::Node@default"][:rows]
      content = node_rows.find { |row| row[:wire] == "content" }
      expect(content[:plan]).to eq("#{prefix}::Node@default")
      expect(content[:render_empty]).to be_nil
      expect(content[:polymorphic_map][:discriminator]).to eq("type")
      expect(content[:polymorphic_map][:fallthrough]).to eq("#{prefix}::Node@default")
      expect(content[:polymorphic_map][:cases]).to eq(
        "node" => "#{prefix}::Node@default",
        "doc" => "#{prefix}::Document@default",
        "section" => "#{prefix}::Section@default",
        "paragraph" => "#{prefix}::Paragraph@default",
      )

      marks = node_rows.find { |row| row[:wire] == "marks" }
      expect(marks[:plan]).to eq("#{prefix}::Mark@default")
      expect(marks[:polymorphic_map][:discriminator]).to eq("type")
      expect(marks[:polymorphic_map][:fallthrough]).to eq("#{prefix}::Mark@default")
      expect(marks[:polymorphic_map][:cases]).to eq(
        "mark" => "#{prefix}::Mark@default",
        "strong" => "#{prefix}::Bold@default",
        "link" => "#{prefix}::Link@default",
      )

      caption = node_rows.find { |row| row[:wire] == "caption" }
      expect(caption[:collection]).to be(false)
      expect(caption[:polymorphic_map][:discriminator]).to eq("type")
      expect(caption[:polymorphic_map][:fallthrough]).to eq("#{prefix}::Node@default")
    end

    it "accepts string config keys, symbol class_map keys, Class targets and alternate wire keys" do
      prefix = "NativeKvValuePolymorphicSpec::Forms"
      zoo = Lutaml::Native::PlanBuilder.build(
        NativeKvValuePolymorphicSpec::Forms::Zoo, :json, :default
      )
      expect(zoo).to be_a(Lutaml::Native::PlanBuilder::Result)
      rows = zoo.graph[:plans]["#{prefix}::Zoo@default"][:rows]
      star = rows.find { |row| row[:wire] == "star" }
      animals = rows.find { |row| row[:wire] == "animals" }
      %w[star animals].each do |wire|
        row = rows.find { |item| item[:wire] == wire }
        expect(row[:polymorphic_map][:discriminator]).to eq("kind")
        expect(row[:polymorphic_map][:fallthrough]).to eq("#{prefix}::Animal@default")
      end
      expect(star[:polymorphic_map][:cases]).to eq(
        "dog" => "#{prefix}::Dog@default",
        "cat" => "#{prefix}::Cat@default",
        "animal" => "#{prefix}::Animal@default",
      )
      expect(animals[:polymorphic_map][:cases]).to eq(
        "dog" => "#{prefix}::Dog@default",
        "cat" => "#{prefix}::Cat@default",
        "animal" => "#{prefix}::Animal@default",
      )
      expect(animals[:render_empty]).to eq("empty")

      wire_zoo = Lutaml::Native::PlanBuilder.build(
        NativeKvValuePolymorphicSpec::Forms::WireZoo, :json, :default
      )
      expect(wire_zoo).to be_a(Lutaml::Native::PlanBuilder::Result)
      wire_rows = wire_zoo.graph[:plans]["#{prefix}::WireZoo@default"][:rows]
      wire_row = wire_rows.find { |row| row[:wire] == "animals" }
      expect(wire_row[:polymorphic_map][:discriminator]).to eq("kindWire")
      expect(wire_row[:polymorphic_map][:cases]).to eq(
        "dog" => "#{prefix}::WireDog@default",
      )
      expect(wire_row[:polymorphic_map][:fallthrough]).to eq(
        "#{prefix}::WireAnimal@default",
      )
    end

    it "refuses unsupported polymorphic forms and reports a named reason" do
      forms = NativeKvValuePolymorphicSpec::Forms
      [
        forms::ArrayZoo,
        forms::TrueZoo,
        forms::NoClassMapZoo,
        forms::EmptyClassMapZoo,
        forms::ConflictingClassMapZoo,
      ].each do |model_class|
        expect(Lutaml::KeyValue::Transform.kv_group_plan(
                 model_class, :json, :default
               )).to be(false)
        failure = Lutaml::Native::PlanBuilder.build(
          model_class, :json, :default
        )
        expect(failure).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
        expect(failure.reason).to include("attribute animals carries")
        expect(failure.reason).to include("polymorphic")
      end

      no_config = Lutaml::Native::PlanBuilder.build(
        forms::NoConfigZoo, :json, :default
      )
      expect(no_config).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(no_config.reason).to include("animals", "polymorphic_class")
    end

    it "refuses a polymorphic collection with scalar members by name and keeps it on the walk" do
      s = NativeKvValuePolymorphicSpec::ScalarMembers
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               s::MixedContent, :json, :default
             )).to be(false)
      failure = Lutaml::Native::PlanBuilder.build(
        s::MixedContent, :json, :default
      )
      expect(failure).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(failure.reason).to include("attribute content", "scalar members")

      json = '{"content":["plain",{"model":"TextPiece","text":"hi"}]}'
      ruby = render_in(:ruby, s::MixedContent, s::MixedContent.from_json(json))
      use_lane(:auto, strict: false) do
        loaded = s::MixedContent.from_json(json)
        expect(loaded.content.map(&:class)).to eq([String, s::TextPiece])
        expect(loaded.content.last.text).to eq("hi")
        expect(s::MixedContent.to_json(loaded)).to eq(ruby[:json])
      end
    end

    it "reports concrete case eligibility failures with a specific reason" do
      forms = NativeKvValuePolymorphicSpec::Forms

      custom_new = Lutaml::Native::PlanBuilder.build(
        forms::CustomNewZoo, :json, :default
      )
      expect(custom_new).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(custom_new.reason).to include(
        "CustomNewAnimal", "custom self.new"
      )

      ranged = Lutaml::Native::PlanBuilder.build(
        forms::RangedZoo, :json, :default
      )
      expect(ranged).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(ranged.reason).to include(
        "RangedAnimal", "not eligible for the compiled key-value lane"
      )

      ghost = Lutaml::Native::PlanBuilder.build(
        forms::GhostZoo, :json, :default
      )
      expect(ghost).to be_a(Lutaml::Native::PlanBuilder::BuildFailure)
      expect(ghost.reason).to include("GhostAnimal", "cannot be resolved")
    end

    it "refuses a polymorphic plan that cannot use the fused native lane" do
      mixed = NativeKvValuePolymorphicSpec::Forms::MixedZoo
      built = Lutaml::Native::PlanBuilder.build(mixed, :json, :default)
      expect(built).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(built.requires_fused).to be(true)

      plan = Lutaml::Native.plan_for(mixed, :json, :default)
      expect(plan).to be_a(Lutaml::Native::PlanFailure)
      expect(plan.reason).to include("fused native KV lane")
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               mixed, :json, :default
             )).to be_truthy
    end
  end

  describe "native lane parity" do
    before do
      skip "lutaml_rs extension is not available" unless
        Lutaml::Native.plan_path_compatible?
    end

    it "emits a Ceradoc-style recursive tree on the native lane without fallback" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      instance = ceradoc_instance
      ruby = render_in(:ruby, c::DocumentBlock, instance)
      expect(ruby[:json]).to include('"type":"DocumentBlock"')
      expect(ruby[:json]).to include('"type":"SectionBlock"')
      expect(ruby[:json]).to include('"type":"ParagraphBlock"')
      expect(ruby[:json]).to include('"text":""')
      expect(ruby[:json]).to include('"children":[]')

      use_lane(:auto, strict: true) do
        expect(c::DocumentBlock.to_json(instance)).to eq(ruby[:json])
        expect(c::DocumentBlock.to_hash(instance)).to eq(ruby[:hash])
      end

      plan = Lutaml::Native.plan_for(c::DocumentBlock, :json, :default)
      expect(plan).to be_a(Lutaml::Native::PlanEntry)
      expect(plan.fusible).to be(true)
      expect(plan.emit_fusible).to be(true)
      expect(plan.result.requires_fused).to be(true)

      use_lane(:auto, strict: true) do
        fused_json = Lutaml::Native.emit_json_source(
          c::DocumentBlock, :default, instance, {}
        )
        expect(fused_json).not_to equal(Lutaml::Native::NOT_HANDLED)
        expect(fused_json).to eq(ruby[:json])
        fused_hash = Lutaml::Native.emit_model(
          c::DocumentBlock, :default, instance, :hash, {}
        )
        expect(fused_hash).not_to equal(Lutaml::Native::NOT_HANDLED)
        expect(fused_hash).to eq(ruby[:hash])
      end
    end

    it "hydrates a Ceradoc-style recursive tree on the native lane without fallback" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      instance = ceradoc_instance
      ruby = render_in(:ruby, c::DocumentBlock, instance)

      json_model = nil
      expect do
        use_lane(:auto, strict: true) do
          json_model = c::DocumentBlock.from_json(ruby[:json])
        end
      end.not_to output.to_stderr
      expect(json_model.title).to eq("")
      expect(json_model.children.map(&:class)).to eq(
        [c::SectionBlock, c::ParagraphBlock],
      )
      section = json_model.children.first
      expect(section.caption).to be_a(c::ParagraphBlock)
      expect(section.caption.text).to eq("caption")
      expect(section.children.map(&:class)).to eq(
        [c::ParagraphBlock, c::ParagraphBlock, c::ParagraphBlock],
      )
      expect(section.children[2].children.first.text).to eq("deep")
      expect(section.children[1].text).to eq("")
      expect(json_model.children.last.children).to eq([])

      ruby_model = hydrate_in(:ruby, c::DocumentBlock, ruby[:json], format: :json)
      expect(NativeKvValuePolymorphicSpec.attributes_state(json_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))

      use_lane(:auto, strict: true) do
        expect(c::DocumentBlock.to_json(json_model)).to eq(ruby[:json])
      end

      hash_model = nil
      expect do
        use_lane(:auto, strict: true) do
          hash_model = c::DocumentBlock.from_hash(ruby[:hash])
        end
      end.not_to output.to_stderr
      expect(hash_model.children.first).to be_a(c::SectionBlock)
      expect(hash_model.children.first.children.first).to be_a(c::ParagraphBlock)
      expect(c::DocumentBlock.to_hash(hash_model)).to eq(ruby[:hash])

      ruby_hash_model = hydrate_in(
        :ruby, c::DocumentBlock, ruby[:hash], format: :hash
      )
      expect(NativeKvValuePolymorphicSpec.attributes_state(hash_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_hash_model))
    end

    it "hydrates and emits YAML with value-level dispatch without fallback" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      section = c::SectionBlock.new(
        level: 1,
        children: [c::ParagraphBlock.new(text: "y")],
      )
      instance = c::DocumentBlock.new(children: [section])
      ruby = render_in(:ruby, c::DocumentBlock, instance, formats: %i[yaml])
      use_lane(:auto, strict: true) do
        expect(c::DocumentBlock.to_yaml(instance)).to eq(ruby[:yaml])
        hydrated = c::DocumentBlock.from_yaml(ruby[:yaml])
        expect(hydrated.children.map(&:class)).to eq([c::SectionBlock])
        expect(hydrated.children.first.children.map(&:class)).to eq(
          [c::ParagraphBlock],
        )
      end
    end

    it "emits programmatic Ceradoc nodes with their default type discriminator" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      instance = c::DocumentBlock.new(
        children: [c::ParagraphBlock.new(text: "typed")],
      )
      ruby = render_in(:ruby, c::DocumentBlock, instance)
      expect(ruby[:json]).to include('"type":"ParagraphBlock"')

      use_lane(:auto, strict: true) do
        expect(c::DocumentBlock.to_json(instance)).to eq(ruby[:json])
        expect(c::DocumentBlock.to_hash(instance)).to eq(ruby[:hash])
      end
    end

    it "hydrates and emits a custom-initialize polymorphic case on the native lane" do
      f = NativeKvValuePolymorphicSpec::Forms
      instance = f::CustomInitZoo.new(
        animals: [f::CustomInitAnimal.new(kind: "custom", name: "C")],
      )
      ruby = render_in(:ruby, f::CustomInitZoo, instance)
      ruby_model = hydrate_in(
        :ruby, f::CustomInitZoo, ruby[:json], format: :json
      )
      native_model = nil
      expect do
        use_lane(:auto, strict: true) do
          native_model = f::CustomInitZoo.from_json(ruby[:json])
        end
      end.not_to output.to_stderr
      expect(native_model.animals.map(&:class)).to eq([f::CustomInitAnimal])
      expect(native_model.animals.first.seeded).to be(true)
      expect(native_model.animals.first.seeded)
        .to eq(ruby_model.animals.first.seeded)
      expect(NativeKvValuePolymorphicSpec.attributes_state(native_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))
      use_lane(:auto, strict: true) do
        expect(f::CustomInitZoo.to_json(native_model)).to eq(ruby[:json])
        expect(f::CustomInitZoo.to_hash(native_model)).to eq(ruby[:hash])
      end
    end

    it "hydrates and emits a DefinitionItem-style custom initialize with term seeding parity" do
      c = NativeKvValuePolymorphicSpec::CustomInitModels
      json = '{"type":"DefinitionItemLike","term":"StructuralElement",' \
             '"terms":["StructuralElement"]}'
      ruby_model = hydrate_in(:ruby, c::DefinitionItemLike, json, format: :json)
      native_model = nil
      expect do
        use_lane(:auto, strict: true) do
          native_model = c::DefinitionItemLike.from_json(json)
        end
      end.not_to output.to_stderr
      expect(native_model.term).to eq("StructuralElement")
      expect(native_model.terms).to eq(["StructuralElement"])
      expect(native_model.term_children).to eq([])
      expect(NativeKvValuePolymorphicSpec.attributes_state(native_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))

      term_only = '{"type":"DefinitionItemLike","term":"T"}'
      ruby_term = hydrate_in(
        :ruby, c::DefinitionItemLike, term_only, format: :json
      )
      native_term = nil
      use_lane(:auto, strict: true) do
        native_term = c::DefinitionItemLike.from_json(term_only)
      end
      expect(native_term.term).to eq("T")
      expect(native_term.terms).to eq(ruby_term.terms)
      expect(NativeKvValuePolymorphicSpec.attributes_state(native_term))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_term))

      direct = c::DefinitionItemLike.new(term: "Direct")
      expect(direct.terms).to eq(["Direct"])
      ruby_direct = render_in(:ruby, c::DefinitionItemLike, direct)
      use_lane(:auto, strict: true) do
        expect(c::DefinitionItemLike.to_json(direct)).to eq(ruby_direct[:json])
        expect(c::DefinitionItemLike.to_hash(direct)).to eq(ruby_direct[:hash])
      end
    end

    it "hydrates and emits a ListItem-style nested alias on the native lane" do
      c = NativeKvValuePolymorphicSpec::CustomInitModels
      json = '{"type":"ListItemLike","marker":"*","content":"a",' \
             '"nested_list":{"type":"NestedListLike","items":["b"]}}'
      ruby_model = hydrate_in(:ruby, c::ListItemLike, json, format: :json)
      ruby = render_in(:ruby, c::ListItemLike, ruby_model)
      native_model = nil
      expect do
        use_lane(:auto, strict: true) do
          native_model = c::ListItemLike.from_json(json)
        end
      end.not_to output.to_stderr
      expect(native_model.nested_list).to be_a(c::NestedListLike)
      expect(native_model.nested).to equal(native_model.nested_list)
      expect(native_model.nested_list.items).to eq(["b"])
      expect(NativeKvValuePolymorphicSpec.attributes_state(native_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))
      use_lane(:auto, strict: true) do
        expect(c::ListItemLike.to_json(native_model)).to eq(ruby[:json])
        expect(c::ListItemLike.to_hash(native_model)).to eq(ruby[:hash])
      end

      direct = c::ListItemLike.new(
        marker: "*", content: "a",
        nested: c::NestedListLike.new(items: ["b"])
      )
      expect(direct.nested_list).to be_a(c::NestedListLike)
      expect(direct.nested).to equal(direct.nested_list)
      ruby_direct = render_in(:ruby, c::ListItemLike, direct)
      use_lane(:auto, strict: true) do
        expect(c::ListItemLike.to_json(direct)).to eq(ruby_direct[:json])
        expect(c::ListItemLike.to_hash(direct)).to eq(ruby_direct[:hash])
      end
    end

    it "hydrates an unknown Ceradoc discriminator as the declared type without fallback" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      json = '{"type":"DocumentBlock","children":[{"type":"UnknownBlock","id":"u1"}]}'

      ruby = hydrate_in(:ruby, c::DocumentBlock, json, format: :json)
      native = nil
      expect do
        use_lane(:auto, strict: true) do
          native = c::DocumentBlock.from_json(json)
        end
      end.not_to output.to_stderr
      expect(native.children.map(&:class)).to eq([c::Base])
      expect(native.children.first.type).to eq("UnknownBlock")
      expect(native.children.first.id).to eq("u1")
      expect(NativeKvValuePolymorphicSpec.attributes_state(native))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby))
    end

    it "emits a Mirror-style recursive tree on the native lane without fallback" do
      m = NativeKvValuePolymorphicSpec::Mirror
      instance = mirror_instance
      ruby = render_in(:ruby, m::Section, instance)
      expect(ruby[:json]).to include('"type":"section"')
      expect(ruby[:json]).to include('"type":"paragraph"')
      expect(ruby[:json]).to include('"type":"strong"')
      expect(ruby[:json]).to include('"type":"link"')
      expect(ruby[:json]).to include('"href":"https://x"')

      use_lane(:auto, strict: true) do
        expect(m::Section.to_json(instance)).to eq(ruby[:json])
        expect(m::Section.to_hash(instance)).to eq(ruby[:hash])
      end

      plan = Lutaml::Native.plan_for(m::Section, :json, :default)
      expect(plan).to be_a(Lutaml::Native::PlanEntry)
      expect(plan.fusible).to be(true)
      expect(plan.emit_fusible).to be(true)
    end

    it "hydrates a Mirror-style recursive tree on the native lane without fallback" do
      m = NativeKvValuePolymorphicSpec::Mirror
      instance = mirror_instance
      ruby = render_in(:ruby, m::Section, instance)

      hydrated = nil
      expect do
        use_lane(:auto, strict: true) do
          hydrated = m::Section.from_json(ruby[:json])
        end
      end.not_to output.to_stderr
      expect(hydrated).to be_a(m::Section)
      expect(hydrated.content.map(&:class)).to eq([m::Paragraph, m::Section])
      paragraph = hydrated.content.first
      expect(paragraph.marks.map(&:class)).to eq([m::Bold, m::Link])
      expect(paragraph.marks.last.attrs.href).to eq("https://x")
      expect(hydrated.caption).to be_a(m::Paragraph)
      expect(hydrated.caption.text).to eq("caption")
      expect(hydrated.content.last.content.first).to be_a(m::Paragraph)

      ruby_model = hydrate_in(:ruby, m::Section, ruby[:json], format: :json)
      expect(NativeKvValuePolymorphicSpec.attributes_state(hydrated))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))

      use_lane(:auto, strict: true) do
        expect(m::Section.to_json(hydrated)).to eq(ruby[:json])
      end

      hash_model = nil
      use_lane(:auto, strict: true) do
        hash_model = m::Section.from_hash(ruby[:hash])
      end
      expect(hash_model.content.first.marks.last).to be_a(m::Link)
      expect(m::Section.to_hash(hash_model)).to eq(ruby[:hash])
    end

    it "resolves concrete case classes nested inside another class" do
      n = NativeKvValuePolymorphicSpec::NestedClass
      json = '{"type":"root","label":"r","content":[' \
             '{"type":"paragraph","label":"p","text":"hi","content":[' \
             '{"type":"paragraph","text":"deep"}]}]}'
      plan = Lutaml::Native.plan_for(n::Node::Root, :json, :default)
      expect(plan).to be_a(Lutaml::Native::PlanEntry)
      expect(plan.result.graph[:plans].keys).to include(
        "#{n::Node::Root.name}@default",
        "#{n::Node::Paragraph.name}@default",
        "#{n::Node.name}@default",
      )
      ruby = render_in(:ruby, n::Node::Root, n::Node::Root.from_json(json))

      hydrated = nil
      expect do
        use_lane(:auto, strict: true) do
          hydrated = n::Node::Root.from_json(json)
        end
      end.not_to output.to_stderr
      expect(hydrated).to be_a(n::Node::Root)
      expect(hydrated.content.map(&:class)).to eq([n::Node::Paragraph])
      expect(hydrated.content.first.content.first).to be_a(n::Node::Paragraph)
      use_lane(:auto, strict: true) do
        expect(n::Node::Root.to_json(hydrated)).to eq(ruby[:json])
      end
    end

    it "dispatches singular and collection items, alternate wire keys, symbol maps and Class targets" do
      f = NativeKvValuePolymorphicSpec::Forms
      doc = {
        "star" => { "kind" => "dog", "name" => "Rex", "bark" => true },
        "animals" => [
          { "kind" => "cat", "name" => "Kit", "meow" => true },
          { "kind" => "animal", "name" => "Plain" },
          { "kind" => "dog", "name" => "Spot", "bark" => false },
        ],
      }
      json = JSON.generate(doc)

      ruby = render_in(:ruby, f::Zoo, f::Zoo.from_json(json))
      use_lane(:auto, strict: true) do
        hydrated = f::Zoo.from_json(json)
        expect(hydrated.star).to be_a(f::Dog)
        expect(hydrated.star.name).to eq("Rex")
        expect(hydrated.animals.map(&:class)).to eq([f::Cat, f::Animal, f::Dog])
        expect(hydrated.animals[0].meow).to be(true)
        expect(hydrated.animals[2].bark).to be(false)
        expect(f::Zoo.to_json(hydrated)).to eq(ruby[:json])

        from_hash = f::Zoo.from_hash(doc)
        expect(from_hash.star).to be_a(f::Dog)
        expect(from_hash.animals.map(&:class)).to eq([f::Cat, f::Animal, f::Dog])
        expect(f::Zoo.to_hash(from_hash)).to eq(ruby[:hash])
      end

      ruby_model = hydrate_in(:ruby, f::Zoo, json, format: :json)
      auto_model = hydrate_in(:auto, f::Zoo, json, format: :json)
      expect(NativeKvValuePolymorphicSpec.attributes_state(auto_model))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))

      wire_json = '{"animals":[{"kindWire":"dog","name":"Rex","bark":true}]}'
      ruby_wire = render_in(:ruby, f::WireZoo, f::WireZoo.from_json(wire_json))
      use_lane(:auto, strict: true) do
        hydrated = f::WireZoo.from_json(wire_json)
        expect(hydrated.animals.map(&:class)).to eq([f::WireDog])
        expect(hydrated.animals.first.kind).to eq("dog")
        expect(f::WireZoo.to_json(hydrated)).to eq(ruby_wire[:json])
        expect(f::WireZoo.to_json(hydrated)).to include('"kindWire":"dog"')
      end
    end

    it "falls back to the declared type for missing or unknown discriminators without lane fallback" do
      f = NativeKvValuePolymorphicSpec::Forms
      doc = {
        "star" => { "name" => "Star" },
        "animals" => [
          { "name" => "Missing" },
          { "kind" => "other", "name" => "Unknown" },
        ],
      }
      json = JSON.generate(doc)

      ruby = render_in(:ruby, f::Zoo, f::Zoo.from_json(json))
      native = nil
      expect do
        use_lane(:auto, strict: true) do
          native = f::Zoo.from_json(json)
        end
      end.not_to output.to_stderr
      expect(native.star).to be_a(f::Animal)
      expect(native.star.name).to eq("Star")
      expect(native.animals.map(&:class)).to eq([f::Animal, f::Animal])
      expect(native.animals.map(&:name)).to eq(["Missing", "Unknown"])
      expect(native.animals.map(&:kind)).to eq([nil, "other"])
      use_lane(:auto, strict: true) do
        expect(f::Zoo.to_json(native)).to eq(ruby[:json])
      end

      ruby_model = hydrate_in(:ruby, f::Zoo, json, format: :json)
      expect(NativeKvValuePolymorphicSpec.attributes_state(native))
        .to eq(NativeKvValuePolymorphicSpec.attributes_state(ruby_model))
    end

    it "dispatches a symbol discriminator attribute against string document keys" do
      f = NativeKvValuePolymorphicSpec::Forms
      json = '{"animals":[{"kind":"dog","name":"Rex","bark":true}]}'
      ruby = render_in(:ruby, f::SymbolAttrZoo, f::SymbolAttrZoo.from_json(json))
      use_lane(:auto, strict: true) do
        hydrated = f::SymbolAttrZoo.from_json(json)
        expect(hydrated.animals.map(&:class)).to eq([f::Dog])
        expect(f::SymbolAttrZoo.to_json(hydrated)).to eq(ruby[:json])
      end
      group_lane = nil
      use_lane(:ruby) { group_lane = f::SymbolAttrZoo.from_json(json) }
      expect(group_lane.animals.map(&:class)).to eq([f::Dog])
    end

    it "keeps the compiled Ruby group lane dispatching value-level polymorphic rows" do
      f = NativeKvValuePolymorphicSpec::Forms
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               f::Zoo, :json, :default
             )).to be_truthy
      json = '{"star":{"kind":"dog","name":"Rex","bark":true},' \
             '"animals":[{"kind":"cat","name":"Kit","meow":true}]}'
      hydrated = nil
      use_lane(:ruby) do
        hydrated = f::Zoo.from_json(json)
      end
      expect(hydrated.star).to be_a(f::Dog)
      expect(hydrated.animals.map(&:class)).to eq([f::Cat])
    end

    it "matches the per-rule Ruby walk for string config keys and symbol class_map keys" do
      f = NativeKvValuePolymorphicSpec::Forms
      expect(Lutaml::KeyValue::Transform.kv_group_plan(
               f::WalkZoo, :json, :default
             )).to be(false)
      expect(Lutaml::Native.plan_for(f::WalkZoo, :json, :default))
        .to be_a(Lutaml::Native::PlanFailure)

      json = '{"animals":[{"kind":"dog","name":"Rex","bark":true},' \
             '{"kind":"cat","name":"Kit","meow":true}],"note":"n"}'
      ruby = render_in(:ruby, f::WalkZoo, f::WalkZoo.from_json(json))
      use_lane(:auto, strict: false) do
        hydrated = f::WalkZoo.from_json(json)
        expect(hydrated.animals.map(&:class)).to eq([f::Dog, f::Cat])
        expect(hydrated.note).to eq("n")
        expect(f::WalkZoo.to_json(hydrated)).to eq(ruby[:json])
      end
    end

    it "counts concrete polymorphic children in the auto-mode size gate" do
      c = NativeKvValuePolymorphicSpec::Ceradoc
      node = c::ParagraphBlock.new(text: "leaf")
      19.times { |index| node = c::ParagraphBlock.new(text: "n#{index}", children: [node]) }
      instance = c::DocumentBlock.new(children: [node])

      ruby = render_in(:ruby, c::DocumentBlock, instance)
      used_native = nil
      use_lane(:auto, strict: false, min_nodes: 16) do
        emitted = Lutaml::Native.emit_json_source(
          c::DocumentBlock, :default, instance, {}
        )
        used_native = !emitted.equal?(Lutaml::Native::NOT_HANDLED)
        expect(emitted).to eq(ruby[:json]) if used_native
      end
      expect(used_native).to be(true)
    end
  end
end
