# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# Delegated XML mappings on the Ruby plan lanes: delegated attribute and
# element rows carry the target's attribute definition and the delegate
# name through compilation, hydration and both emission lanes; the
# interpretive walk's implicit default write for absent delegated rules
# (and its target instantiation) has the same state on the plan hydrator.
module DelegatedAttributePlanSpec
  class Target < Lutaml::Model::Serializable
    attribute :color, :string
    attribute :finish, :string, default: -> { "yes" }
    attribute :note, :string, default: -> { "defnote" }
    attribute :count, :integer, default: 5

    xml do
      element "tgt"
      map_attribute "finish", to: :finish
      map_element "note", to: :note
    end
  end

  class Envelope < Lutaml::Model::Serializable
    attribute :display, :string, default: -> { "block" }
    attribute :style, Target

    xml do
      element "math"
      map_attribute :display, to: :display
      map_attribute "color", to: :color, delegate: :style
      map_attribute "finish", to: :finish, delegate: :style
      map_attribute "extra", to: :note, delegate: :style, render_nil: true
      map_element "note", to: :note, delegate: :style
      map_element "count", to: :count, delegate: :style, render_default: true
    end
  end

  class EnvelopeDefault < Lutaml::Model::Serializable
    attribute :style, Target, default: -> { Target.new }

    xml do
      element "reg"
      map_attribute "finish", to: :finish, delegate: :style,
                              render_default: true
      map_element "note", to: :note, delegate: :style
    end
  end

  class OrderedEnvelope < Lutaml::Model::Serializable
    attribute :style, Target

    xml do
      element "holder"
      ordered
      map_attribute "finish", to: :finish, delegate: :style
      map_element "note", to: :note, delegate: :style
      map_element "tgt", to: :style
    end
  end
end

RSpec.describe "delegated XML mappings on the plan lanes" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def lanes(instance, options = {})
    result = {}
    [true, false].each do |fast|
      Lutaml::Model::Config.instance.xml_plan_fast_path = fast
      result[fast] = instance.to_xml(options.dup)
    end
    result
  end

  def expect_emit_parity(instance, options = {})
    result = lanes(instance, options)
    expect(result[true]).to eq(result[false])
    result[true]
  end

  def parse_lanes(klass, xml)
    result = {}
    [true, false].each do |fast|
      Lutaml::Model::Config.instance.xml_plan_fast_path = fast
      result[fast] = klass.from_xml(xml)
    end
    result
  end

  def state(model)
    style = model.style
    display = if model.is_a?(DelegatedAttributePlanSpec::Envelope)
                model.display
              end
    [
      display,
      style&.class,
      style&.color,
      style&.finish,
      style&.note,
      style&.count,
      style&.using_default?(:color),
      style&.using_default?(:finish),
      style&.using_default?(:note),
      style&.using_default?(:count),
    ]
  end

  it "emits delegated attributes and elements on the plan lanes" do
    target = DelegatedAttributePlanSpec::Target.new(
      color: "blue", finish: "matte", note: "n", count: 3,
    )
    instance = DelegatedAttributePlanSpec::Envelope.new(
      display: "inline", style: target,
    )

    out = expect_emit_parity(instance)
    expect(out).to include(
      %(<math display="inline" color="blue" finish="matte" extra="n">),
    )
    expect(out).to include("<note>n</note>", "<count>3</count>")

    expect_emit_parity(DelegatedAttributePlanSpec::Envelope.new)
    expect_emit_parity(
      DelegatedAttributePlanSpec::EnvelopeDefault.new,
      { declaration: true, indent: 0 },
    )
  end

  it "hydrates delegated rules identically to the interpretive lane" do
    [
      "<math/>",
      %(<math display="true" color="red" finish="matte" extra="x">) +
        "<note>n</note><count>3</count></math>",
      %(<math color="red"><note>n</note></math>),
    ].each do |xml|
      parsed = parse_lanes(DelegatedAttributePlanSpec::Envelope, xml)
      expect(state(parsed[true])).to eq(state(parsed[false]))

      emitted = lanes(parsed[true])
      expect(emitted[true]).to eq(emitted[false])
    end

    parsed = parse_lanes(DelegatedAttributePlanSpec::EnvelopeDefault, "<reg/>")
    expect(state(parsed[true])).to eq(state(parsed[false]))
    expect(parsed[true].style.finish).to eq("yes")
    expect(parsed[true].style.note).to eq("defnote")
    emitted = lanes(parsed[true])
    expect(emitted[true]).to eq(emitted[false])
  end

  it "skips a nil delegate target under a render_nil policy" do
    instance = DelegatedAttributePlanSpec::Envelope.new(display: "x")
    out = expect_emit_parity(instance)

    expect(out).to include(%(display="x"))
    expect(out).not_to include("extra")
    expect(out).not_to include("finish")
  end

  it "keeps delegated rules ordered around a nested target replacement" do
    [
      %(<holder><tgt finish="x"><note>y</note></tgt></holder>),
      %(<holder finish="m"><note>n</note><tgt finish="x">) +
        "<note>y</note></tgt></holder>",
    ].each do |xml|
      parsed = parse_lanes(DelegatedAttributePlanSpec::OrderedEnvelope, xml)
      expect(state(parsed[true])).to eq(state(parsed[false]))

      emitted = lanes(parsed[true])
      expect(emitted[true]).to eq(emitted[false])
    end
  end
end
