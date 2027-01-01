# frozen_string_literal: true

# The engine's ops lane spells prefix:local for every EXACT row and
# cannot express the default-xmlns form — so namespaced trees ride
# the lane only under a prefixed-preserved root carrying qualified
# element rows. Constructed and default-parsed roots pin the
# default-xmlns form and MUST take the DOM lane (uniword bold/custprops
# format regressions when the lane admitted them). A :blank row is in
# no namespace; the DOM lane and the interpretive writer spell it bare
# (the ops lane would inherit the root prefix instead), so those trees
# stay on the DOM lane for byte parity.

require "lutaml/model"
require "lutaml/xml/leptris"

RSpec.describe Lutaml::Xml::Leptris::NativeEmission do
  # The gem can install without a native library for this platform
  # (no arm64-darwin build of leptris 1.10.9.0); a top-level require
  # then failed the whole file at load time.
  before do
    require "leptris/xml/ffi"
  rescue LoadError
    skip "leptris not available"
  end

  let(:ex_namespace) do
    Class.new(Lutaml::Xml::W3c::XmlNamespace) do
      uri "http://example.com/ns"
      prefix_default "ex"
      element_form_default :qualified
    end
  end

  let(:model_class) do
    ns = ex_namespace
    Class.new do
      include Lutaml::Model::Serialize

      attribute :id, :string
      attribute :value, :string

      xml do
        namespace ns
        element "element"
        map_element "id", to: :id
        map_element "value", to: :value
      end

      def self.name
        "NsEmissionModel"
      end
    end
  end

  let(:register) { Lutaml::Model::Config.default_register }
  let(:plan) { Lutaml::Xml::Leptris::PlanCompiler.compile(model_class, register) }

  it "rejects a constructed namespaced tree in the compatibility gate" do
    expect(described_class.compatible?(plan)).to be(false)
  end

  it "serializes constructed namespaced models in the default-xmlns format" do
    xml = model_class.new(id: "7", value: "hello").to_xml
    expect(xml).to include('<element xmlns="http://example.com/ns"')
    expect(xml).not_to include("ex:")
  end

  it "admits a namespaced tree under a prefixed-preserved root" do
    source = '<ex:element xmlns:ex="http://example.com/ns">' \
             "<ex:id>7</ex:id><ex:value>hello</ex:value></ex:element>"
    instance = model_class.from_xml(source)
    expect(instance.xml_namespace_prefix).to eq("ex")
    expect(described_class.compatible?(plan, instance, register)).to be(true)
    native = described_class.emit(instance, plan, register)
    expect(native).to include("ex:element")
    reparsed = model_class.from_xml(native)
    expect(reparsed.id).to eq("7")
    expect(reparsed.value).to eq("hello")
  end

  context "when child rows are in the blank namespace (:blank)" do
    let(:unqualified_namespace) do
      Class.new(Lutaml::Xml::W3c::XmlNamespace) do
        uri "http://example.com/ns"
        prefix_default "ex"
      end
    end

    let(:unqualified_model) do
      ns = unqualified_namespace
      Class.new do
        include Lutaml::Model::Serialize

        attribute :id, :string
        attribute :value, :string

        xml do
          namespace ns
          element "element"
          map_element "id", to: :id
          map_element "value", to: :value
        end

        def self.name
          "NsEmissionUnqualifiedModel"
        end
      end
    end

    it "keeps a prefixed-parsed tree on the DOM lane and matches the interpretive writer" do
      source = '<ex:element xmlns:ex="http://example.com/ns">' \
               "<ex:id>7</ex:id><ex:value>hello</ex:value></ex:element>"
      previous = Lutaml::Model::Config.instance.xml_plan_fast_path
      Lutaml::Model::Config.with_adapter(xml: :leptris) do
        unqualified_plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
          unqualified_model, register
        )
        instance = unqualified_model.from_xml(source)
        expect(instance.xml_namespace_prefix).to eq("ex")
        expect(
          described_class.compatible?(unqualified_plan, instance, register),
        ).to be(false)

        Lutaml::Model::Config.instance.xml_plan_fast_path = true
        fast = instance.to_xml
        Lutaml::Model::Config.instance.xml_plan_fast_path = false
        slow = instance.to_xml
        expect(fast).to eq(slow)
        expect(fast).to include("<id>7</id>").and include(
          "<value>hello</value>",
        )
        expect(fast).to include("<ex:element").and include(
          %(xmlns:ex="http://example.com/ns"),
        )
        expect(fast).not_to include("<ex:id>")
      end
    ensure
      Lutaml::Model::Config.instance.xml_plan_fast_path = previous
    end
  end
end
