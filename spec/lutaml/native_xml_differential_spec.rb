# frozen_string_literal: true

require "spec_helper"

# lutaml#2137: the native XML plan lane through the Magnus bridge. Eligible
# XML plans hydrate and emit through the bundled extension; ineligible shapes
# fall back to the Ruby/leptris lane by name under the strict/auto contract.
module NativeXmlDifferentialSpec
  class Child < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :count, :integer

    xml do
      element "child"
      map_element "label", to: :label
      map_element "count", to: :count
    end
  end

  class Record < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :title, :string
    attribute :count, :integer
    attribute :active, :boolean
    attribute :tags, :string, collection: true
    attribute :child, Child
    attribute :children, Child, collection: true

    xml do
      element "record"
      map_attribute "id", to: :id
      map_element "title", to: :title
      map_element "count", to: :count
      map_element "active", to: :active
      map_element "tag", to: :tags
      map_element "child", to: :child
      map_element "kid", to: :children
    end
  end

  class CdataRecord < Lutaml::Model::Serializable
    attribute :label, :string

    xml do
      element "labeled"
      map_element "label", to: :label, cdata: true
    end
  end

  class SpellingRecord < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "s"
      map_element %w[name alias], to: :name
    end
  end

  class OrderedRecord < Lutaml::Model::Serializable
    attribute :alpha, :string
    attribute :beta, :string

    xml do
      element "ordered"
      ordered
      map_element "alpha", to: :alpha
      map_element "beta", to: :beta
    end
  end

  class MixedRecord < Lutaml::Model::Serializable
    attribute :a, :string
    attribute :parts, :string, collection: true

    xml do
      element "mixed"
      mixed_content
      map_element "a", to: :a
      map_content to: :parts
    end
  end

  class RawRecord < Lutaml::Model::Serializable
    attribute :body, :string

    xml do
      element "raw"
      map_element "body", to: :body, raw: :element
    end
  end

  class NativeNamespace < Lutaml::Xml::Namespace
    uri "urn:native:ns"
    prefix_default "ns"
    element_form_default :qualified
  end

  class NamespacedRecord < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "doc"
      namespace NativeNamespace
      map_element "title", to: :title
    end
  end

  class RenderNilRecord < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "render"
      map_element "title", to: :title, render_nil: true
    end
  end

  class DerivedRecord < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :computed, :string, method: :get_computed

    xml do
      element "derived"
      map_attribute "id", to: :id
      map_element "computed", to: :computed
    end

    def get_computed
      "#{id}-computed"
    end
  end

  RECORD_XML = '<record id="r1"><title>Hello</title><count>3</count>' \
               "<active>true</active><tag>a</tag><tag>b</tag>" \
               "<child><label>c</label><count>2</count></child>" \
               "<kid><label>k1</label></kid>" \
               "<kid><label>k2</label><count>5</count></kid></record>"
  MINIMAL_XML = "<record><title>only</title></record>"
  CDATA_XML = "<labeled><label><![CDATA[<x & y>]]></label></labeled>"
  SPELLING_XML = "<s><alias>first</alias><name>second</name></s>"

  CASES = [
    ["attributes, scalars, collections and nested models", Record, RECORD_XML],
    ["minimal record", Record, MINIMAL_XML],
    ["cdata rule", CdataRecord, CDATA_XML],
    ["multi-spelling rows", SpellingRecord, SPELLING_XML],
  ].freeze

  INELIGIBLE = [
    ["ordered model", OrderedRecord,
     "<ordered><alpha>a</alpha><beta>b</beta></ordered>",
     /ordered or mixed content/],
    ["mixed content model", MixedRecord,
     "<mixed>t<a>A</a></mixed>", /ordered or mixed content/],
    ["raw element model", RawRecord,
     "<raw><body><inner/></body></raw>", /raw row/],
    ["namespaced model", NamespacedRecord,
     '<ns:doc xmlns:ns="urn:native:ns"><ns:title>t</ns:title></ns:doc>',
     /declares namespaces/],
    ["derived attribute model", DerivedRecord,
     '<derived id="d1"><computed>decoy</computed></derived>',
     /derived attribute/],
  ].freeze

  def self.values(value)
    case value
    when Lutaml::Model::Serialize
      value.class.attributes(value.lutaml_register).keys.to_h do |name|
        [name, [values(value.public_send(name)), value.using_default?(name)]]
      end
    when ::Array
      value.map { |item| values(item) }
    else
      value
    end
  end

  def self.signature(instance)
    order = instance.element_order&.map { |entry| [entry.node_type, entry.name] }
    values(instance).merge(__order__: order)
  end
end

RSpec.describe "Native XML plan differential corpus" do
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
    skip "lutaml_rs extension does not advertise the XML plan lane" unless
      Lutaml::Native.xml_plan_compatible?
  end

  def use_lane(lane)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = false
    Lutaml::Model::Config.native_kv_min_nodes = 0
    Lutaml::Model::Config.native_kv_min_bytes = 0
    yield
  end

  def use_strict_lane(lane = :native)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = true
    Lutaml::Model::Config.native_kv_min_nodes = 0
    Lutaml::Model::Config.native_kv_min_bytes = 0
    yield
  end

  # Return values of every `Lutaml::Native.emit_xml_source` call made by
  # the block, so a test can tell the native emission lane (a rendered
  # String) apart from the fallback sentinel.
  def native_xml_emit_returns(&block)
    returns = []
    trace = TracePoint.new(:return) do |tp|
      next unless tp.method_id == :emit_xml_source
      next unless tp.defined_class == Lutaml::Native.singleton_class

      returns << tp.return_value
    end
    trace.enable(&block)
    returns
  end

  it "advertises the xml_plan capability and seam gate" do
    expect(Lutaml::Native.native_capabilities).to include(:xml_plan)
    expect(Lutaml::Native.xml_plan_compatible?).to be(true)
  end

  it "lowers eligible XML plans into the wire row vocabulary" do
    plan = Lutaml::Native.plan_for(NativeXmlDifferentialSpec::Record, :xml, :default)
    expect(plan).to be_a(Lutaml::Native::PlanEntry)
    plans = plan.result.graph[:plans]
    expect(plans.keys).to contain_exactly(
      "NativeXmlDifferentialSpec::Record@default",
      "NativeXmlDifferentialSpec::Child@default",
    )

    root = plans.fetch("NativeXmlDifferentialSpec::Record@default")
    expect(root[:format]).to eq("xml")
    expect(root[:root]).to eq("record")
    kinds = root[:rows].map { |row| row[:kind] }
    expect(kinds).to include("attribute", "scalar", "collection_native", "nested")

    child = plans.fetch("NativeXmlDifferentialSpec::Child@default")
    expect(child[:root]).to eq("child")
    expect(child[:rows].map { |row| row[:kind] }).to eq(%w[scalar scalar])
  end

  NativeXmlDifferentialSpec::CASES.each do |label, model_class, xml|
    it "hydrates and emits #{label} identically on the native and Ruby lanes" do
      ruby_instance = use_lane(:ruby) { model_class.from_xml(xml) }
      native_instance = use_lane(:native) { model_class.from_xml(xml) }
      native_direct = use_lane(:native) do
        Lutaml::Native.hydrate_xml_source(model_class, :default, xml)
      end

      expect(native_direct).not_to equal(Lutaml::Native::NOT_HANDLED)
      expect(native_direct).to be_a(model_class)
      expect(NativeXmlDifferentialSpec.values(native_direct))
        .to eq(NativeXmlDifferentialSpec.values(ruby_instance))
      expect(NativeXmlDifferentialSpec.signature(native_instance))
        .to eq(NativeXmlDifferentialSpec.signature(ruby_instance))

      ruby_xml = use_lane(:ruby) { ruby_instance.to_xml }
      native_xml = use_lane(:native) { native_instance.to_xml }
      direct_xml = use_lane(:native) do
        Lutaml::Native.emit_xml_source(
          model_class, :default, native_instance, {}
        )
      end
      expect(native_xml).to eq(ruby_xml)
      expect(direct_xml).to eq(ruby_xml)
    end
  end

  it "emits constructed models identically on the native and Ruby lanes" do
    instance = NativeXmlDifferentialSpec::Record.new(
      id: "x", title: "T", count: 7, active: false,
      tags: %w[t1 t2],
      child: NativeXmlDifferentialSpec::Child.new(label: "c", count: 2),
      children: [NativeXmlDifferentialSpec::Child.new(label: "k")]
    )
    ruby_xml = use_lane(:ruby) { instance.to_xml }
    native_xml = use_lane(:native) { instance.to_xml }
    expect(native_xml).to eq(ruby_xml)
  end

  it "emits default instance XML through the native emitter" do
    constructed = NativeXmlDifferentialSpec::Record.new(
      id: "x", title: "T", count: 7, active: false,
      tags: %w[t1 t2],
      child: NativeXmlDifferentialSpec::Child.new(label: "c", count: 2),
      children: [NativeXmlDifferentialSpec::Child.new(label: "k")]
    )
    ruby_parsed_xml = use_lane(:ruby) do
      NativeXmlDifferentialSpec::Record
        .from_xml(NativeXmlDifferentialSpec::RECORD_XML).to_xml
    end
    ruby_constructed_xml = use_lane(:ruby) { constructed.to_xml }

    use_lane(:native) do
      parsed = NativeXmlDifferentialSpec::Record
        .from_xml(NativeXmlDifferentialSpec::RECORD_XML)
      parsed_xml = nil
      parsed_returns = native_xml_emit_returns { parsed_xml = parsed.to_xml }
      expect(parsed_xml).to eq(ruby_parsed_xml)
      expect(parsed_xml).to eq(
        NativeXmlDifferentialSpec::Record.to_xml(parsed),
      )
      expect(parsed_returns).to include(ruby_parsed_xml)
      expect(parsed_returns).not_to include(Lutaml::Native::NOT_HANDLED)

      constructed_xml = nil
      constructed_returns = native_xml_emit_returns do
        constructed_xml = constructed.to_xml
      end
      expect(constructed_xml).to eq(ruby_constructed_xml)
      expect(constructed_xml).to eq(
        NativeXmlDifferentialSpec::Record.to_xml(constructed),
      )
      expect(constructed_returns).to include(ruby_constructed_xml)
      expect(constructed_returns).not_to include(Lutaml::Native::NOT_HANDLED)
    end
  end

  it "keeps option-bearing XML emission on the Ruby lane byte-for-byte" do
    instance = NativeXmlDifferentialSpec::Record.new(
      id: "x", title: "café", count: 7, active: false,
      tags: %w[t1 t2],
      child: NativeXmlDifferentialSpec::Child.new(label: "café", count: 2),
      children: [NativeXmlDifferentialSpec::Child.new(label: "k")]
    )

    [{ encoding: "UTF-8" }, { parse_encoding: "ISO-8859-1" },
     { declaration: true }].each do |options|
      ruby_xml = use_lane(:ruby) { instance.to_xml(**options) }
      native_xml = nil
      returns = nil
      use_lane(:native) do
        returns = native_xml_emit_returns do
          native_xml = instance.to_xml(**options)
        end
      end
      expect(native_xml).to eq(ruby_xml), "options: #{options.inspect}"
      expect(returns.grep(String)).to be_empty, "options: #{options.inspect}"
    end

    use_lane(:native) do
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::Record, :default, instance,
          { parse_encoding: "UTF-8" }
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::Record, :default, instance,
          { encoding: "UTF-8" }
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)
    end
  end

  it "keeps declaration-bearing parsed XML on the Ruby lane" do
    xml = %(<?xml version="1.0" encoding="UTF-8"?>#{NativeXmlDifferentialSpec::RECORD_XML})
    ruby_xml = use_lane(:ruby) do
      NativeXmlDifferentialSpec::Record.from_xml(xml).to_xml
    end
    use_lane(:native) do
      parsed = NativeXmlDifferentialSpec::Record.from_xml(xml)
      native_xml = nil
      returns = native_xml_emit_returns { native_xml = parsed.to_xml }
      expect(native_xml).to eq(ruby_xml)
      expect(returns.grep(String)).to be_empty
    end
  end

  NativeXmlDifferentialSpec::INELIGIBLE.each do |label, model_class, xml, reason|
    it "falls back by name for the #{label}" do
      plan = Lutaml::Native.plan_for(model_class, :xml, :default)
      expect(plan).to be_a(Lutaml::Native::PlanFailure)
      expect(plan.reason).to match(reason)

      use_lane(:auto) do
        expect(
          Lutaml::Native.hydrate_xml_source(model_class, :default, xml),
        ).to equal(Lutaml::Native::NOT_HANDLED)
        instance = model_class.from_xml(xml)
        expect(instance).to be_a(model_class)
        expect(
          Lutaml::Native.emit_xml_source(model_class, :default, instance, {}),
        ).to equal(Lutaml::Native::NOT_HANDLED)
      end

      use_strict_lane(:native) do
        expect { model_class.from_xml(xml) }
          .to raise_error(Lutaml::Native::FallbackError, reason)
      end
    end
  end

  it "falls back by name for emission policies while hydrating natively" do
    plan = Lutaml::Native.plan_for(
      NativeXmlDifferentialSpec::RenderNilRecord, :xml, :default
    )
    expect(plan).to be_a(Lutaml::Native::PlanEntry)
    expect(plan.result.emission_compatible).to be(false)
    expect(plan.result.emission_reason).to eq("render_nil policy")

    instance = NativeXmlDifferentialSpec::RenderNilRecord.new(title: "t")
    use_lane(:native) do
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::RenderNilRecord, :default, instance, {}
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)
    end

    hydrated = use_lane(:native) do
      Lutaml::Native.hydrate_xml_source(
        NativeXmlDifferentialSpec::RenderNilRecord,
        :default,
        "<render><title>t</title></render>",
      )
    end
    expect(hydrated).to be_a(NativeXmlDifferentialSpec::RenderNilRecord)
    expect(use_lane(:native) { instance.to_xml })
      .to eq(use_lane(:ruby) { instance.to_xml })

    use_strict_lane(:native) do
      expect do
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::RenderNilRecord, :default, instance, {}
        )
      end.to raise_error(Lutaml::Native::FallbackError, /render_nil policy/)
    end
  end

  it "preserves a source default namespace declaration on a namespace-less model" do
    xml = '<record xmlns="urn:foo"><title>t</title></record>'
    ruby_instance = use_lane(:ruby) do
      NativeXmlDifferentialSpec::Record.from_xml(xml)
    end
    native_instance = use_lane(:native) do
      NativeXmlDifferentialSpec::Record.from_xml(xml)
    end
    expect(native_instance.import_declaration_plan).not_to be_nil
    expect(use_lane(:native) { native_instance.to_xml })
      .to eq(use_lane(:ruby) { ruby_instance.to_xml })
  end

  it "never uses the native lane when native_kv_lane is :ruby" do
    instance = NativeXmlDifferentialSpec::Record.new(title: "t")
    use_lane(:ruby) do
      expect(
        Lutaml::Native.hydrate_xml_source(
          NativeXmlDifferentialSpec::Record, :default,
          NativeXmlDifferentialSpec::RECORD_XML
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::Record, :default, instance, {}
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)
    end
  end

  it "raises for the strict native XML lane from a worker Ractor" do
    skip_without_ractor_workers

    error = begin
      ractor = Ractor.new do
        Lutaml::Model::Config.native_kv_lane = :native
        Lutaml::Model::Config.native_strict = true
        Lutaml::Native.hydrate_xml_source(
          NativeXmlDifferentialSpec::Record,
          :default,
          NativeXmlDifferentialSpec::RECORD_XML,
        )
      end
      ractor.respond_to?(:value) ? ractor.value : ractor.take
      nil
    rescue Ractor::RemoteError => e
      e.cause || e
    end
    expect(error).to be_a(Lutaml::Native::FallbackError)
    expect(error.message)
      .to include("native XML lane runs only in the main Ractor")
  end

  it "keeps small XML sources on the Ruby lane in auto mode" do
    xml = NativeXmlDifferentialSpec::RECORD_XML
    use_lane(:auto) do
      Lutaml::Model::Config.native_kv_min_bytes = xml.bytesize + 1
      expect(
        Lutaml::Native.hydrate_xml_source(
          NativeXmlDifferentialSpec::Record, :default, xml
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)

      Lutaml::Model::Config.native_kv_min_bytes = 0
      expect(
        Lutaml::Native.hydrate_xml_source(
          NativeXmlDifferentialSpec::Record, :default, xml
        ),
      ).to be_a(NativeXmlDifferentialSpec::Record)
    end
  end

  it "keeps small model trees on the Ruby lane for emission in auto mode" do
    instance = NativeXmlDifferentialSpec::Record.new(title: "t")
    use_lane(:auto) do
      Lutaml::Model::Config.native_kv_min_nodes = 100
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::Record, :default, instance, {}
        ),
      ).to equal(Lutaml::Native::NOT_HANDLED)

      Lutaml::Model::Config.native_kv_min_nodes = 0
      expect(
        Lutaml::Native.emit_xml_source(
          NativeXmlDifferentialSpec::Record, :default, instance, {}
        ),
      ).to include("<title>t</title>")
    end
  end
end
